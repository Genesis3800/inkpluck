"""Regression checks for the release command's version policy, Apple receipts and draft boundaries."""
from contextlib import redirect_stdout
from importlib.machinery import SourceFileLoader
from importlib.util import module_from_spec, spec_from_loader
import io
import json
from pathlib import Path
import plistlib
import runpy
from subprocess import CompletedProcess
import tempfile
import unittest
from unittest.mock import patch

loader = SourceFileLoader("inkpluck_release", str(Path(__file__).resolve().parents[2] / "Scripts/release"))
release = module_from_spec(spec_from_loader(loader.name, loader))
loader.exec_module(release)


def record(tag="v0.8.1", build=None, draft=True):
    assets = [] if build is None else [{"name": f"Inkpluck-{build}.dmg"}]
    return dict(tag_name=tag, id=42, draft=draft, prerelease=False, target_commitish="old", assets=assets)


class Draft:
    """The parts of GitHub's draft API used for a replacement. It can stop after any number of writes."""
    def __init__(self, assets, remaining=None):
        self.assets, self.remaining, self.target = dict(assets), remaining, "old"

    def release(self):
        assets = [dict(id=name, name=name, digest=value, state="uploaded") for name, value in self.assets.items()]
        return dict(record("v1.0.0"), target_commitish=self.target, assets=assets, html_url="draft-url")

    def write(self):
        if self.remaining == 0:
            raise InterruptedError
        if self.remaining is not None:
            self.remaining -= 1

    def api(self, endpoint, *options):
        fields = dict(option.split("=", 1) for option in options if "=" in option)
        if options:
            self.write()
        if endpoint.startswith("releases/assets/"):
            if fields["name"] in self.assets:
                raise AssertionError("GitHub rejects a name that is already in use")
            self.assets[fields["name"]] = self.assets.pop(endpoint.rsplit("/", 1)[1])
            return {}
        self.target = fields.get("target_commitish", self.target)
        return self.release()

    def run(self, *command, **kwargs):
        self.write()
        if "DELETE" in command:
            del self.assets[command[4].rsplit("/", 1)[1]]
            return
        name = command[4].split("name=", 1)[1]
        if name in self.assets:
            raise AssertionError("GitHub rejects a name that is already in use")
        self.assets[name] = "sha256:" + release.digest(command[command.index("--input") + 1])


class Trial:
    """Runs of the release command with every outside tool replaced: no network, git, Xcode or Keychain. GitHub main, the
    project's build number and the draft can change between runs, as they can between the two commands in RELEASING.md."""
    def __init__(self, main, draft=None, build=35):
        self.main, self.draft, self.build = main, draft, build
        self.snapshots, self.archived, self.staged = [], [], []

    def api(self, endpoint, *options):
        # A draft's commit is always an earlier commit of main here.
        return {"merge_base_commit": {"sha": self.draft["target_commitish"]}} if endpoint.startswith("compare/") else {"sha": self.main}

    def snapshot(self, commit, source):
        self.snapshots.append(commit)
        (source / "Inkpluck.xcodeproj").mkdir(parents=True)
        (source / "Inkpluck.xcodeproj/project.pbxproj").write_text(f"CURRENT_PROJECT_VERSION = {self.build};")
        (source / "Configuration").mkdir()
        (source / "Configuration/GitHubRelease.xcconfig").write_text("INKPLUCK_UPDATE_PUBLIC_KEY = test-key\n")
        (source / "CHANGELOG.md").write_text("# Changelog\n\n## 2.0.1\n\n- Fixes.\n")

    def archive(self, source, work, dmg, version, build, packages, public, identity, non_notarized):
        self.archived.append((self.snapshots[-1], build))
        dmg.write_bytes(b"installer built from " + self.snapshots[-1].encode())

    def run(self, *command, **kwargs):
        if Path(command[0]).name == "generate_appcast":
            command[-2].write_bytes(b"signed feed")

    def stage(self, kind):
        return lambda existing, tag, sha, files: self.staged.append((kind, sha))

    def prepare(self, base, **options):
        """What the command printed."""
        printed = io.StringIO()
        with patch.object(release, "api", side_effect=self.api), \
                patch.object(release, "github_releases", side_effect=lambda: [self.draft] if self.draft else []), \
                patch.object(release, "verify_target"), patch.object(release, "snapshot", side_effect=self.snapshot), \
                patch.object(release, "signing_identity"), patch.object(release, "notarize"), \
                patch.object(release, "run", side_effect=self.run), patch.object(release, "output", return_value="test-key"), \
                patch.object(release, "archive_and_package", side_effect=self.archive), patch.object(release, "verify_channel"), \
                patch.object(release, "stage_draft", side_effect=self.stage("staged")), \
                patch.object(release, "replace_draft", side_effect=self.stage("replaced")), redirect_stdout(printed):
            release.prepare("2.0.1", False, base, non_notarized=True, **options)
        return printed.getvalue()


class ReleaseChecks(unittest.TestCase):
    def test_non_notarized_archive_keeps_the_production_identity_and_sandbox(self):
        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            source = release.ROOT
            app = work / "Inkpluck.xcarchive/Products/Applications/Inkpluck.app"
            info = {"CFBundleIdentifier": "local.inkpluck.Inkpluck", "CFBundleVersion": "19",
                    "CFBundleShortVersionString": "1.0.0", "SUPublicEDKey": "test-key", "SUFeedURL": release.FEED,
                    "SURequireSignedFeed": True, "SUVerifyUpdateBeforeExtraction": True}
            (app / "Contents/Resources").mkdir(parents=True)
            (app / "Contents/Info.plist").write_bytes(plistlib.dumps(info))
            (app / "Contents/Resources/CHANGELOG.md").write_bytes((source / "CHANGELOG.md").read_bytes())
            dmg = work / "Inkpluck-19.dmg"

            def simulate(*command, **kwargs):
                if command[:2] == ("hdiutil", "create"):
                    self.assertEqual(command[command.index("-volname") + 1], "Inkpluck")
                    self.assertEqual(command[command.index("-format") + 1], "UDRO")
                    command[-1].write_bytes(b"disk image")
                if command[:2] == ("hdiutil", "convert"):
                    self.assertEqual(command[command.index("-format") + 1], "ULMO")
                    command[command.index("-o") + 1].write_bytes(command[3].read_bytes())

            with patch.object(release, "run", side_effect=simulate) as run:
                release.archive_and_package(source, work, dmg, "1.0.0", 19, work / "packages", "test-key", None, True)
            archive_command = run.call_args_list[0].args
            self.assertEqual(archive_command[archive_command.index("-xcconfig") + 1],
                             source / "Configuration/GitHubRelease.xcconfig")
            entitlements_argument = next(arg for arg in archive_command if str(arg).startswith("CODE_SIGN_ENTITLEMENTS="))
            permissions = release.read_plist(Path(entitlements_argument.split("=", 1)[1]))
            expected = release.read_plist(source / "Configuration/Inkpluck.entitlements")
            expected["com.apple.security.cs.disable-library-validation"] = True
            self.assertEqual(permissions, expected)
            # The checks must see the app exactly as it is packaged.
            steps = [call.args for call in run.call_args_list]
            trimmed = steps.index((source / "Scripts/trim-sparkle", app))
            checked = steps.index((source / "Scripts/check-release", app, "--non-notarized"))
            self.assertLess(trimmed, checked)
            self.assertIn(("ditto", work / "Inkpluck.xcarchive/dSYMs", work / "dSYMs"), steps)
            self.assertEqual(dmg.read_bytes(), b"disk image")

    def test_non_notarized_candidate_survives_local_trial_and_stages_the_same_files(self):
        sha = "a" * 40
        draft = record("v1.0.0")

        def snapshot(commit, source):
            self.assertEqual(commit, sha)
            project = source / "Inkpluck.xcodeproj"
            project.mkdir(parents=True)
            (project / "project.pbxproj").write_text("CURRENT_PROJECT_VERSION = 19;")
            config = source / "Configuration"
            config.mkdir()
            (config / "GitHubRelease.xcconfig").write_text("INKPLUCK_UPDATE_PUBLIC_KEY = test-key\n")
            (source / "CHANGELOG.md").write_text("# Changelog\n\n## 1.0.0\n\n- First release.\n")

        def archive(source, work, dmg, version, build, packages, public, identity, non_notarized):
            self.assertEqual((version, build, public, identity, non_notarized), ("1.0.0", 19, "test-key", None, True))
            dmg.write_bytes(b"candidate")

        def run(*command, **kwargs):
            if Path(command[0]).name == "generate_appcast":
                self.assertEqual(command[1:3], ("--account", "Inkpluck"))
                command[-2].write_bytes(b"signed feed")
            self.assertNotIn("stapler", command)
            self.assertNotIn("notarytool", command)

        with tempfile.TemporaryDirectory() as directory:
            base = Path(directory)
            receipt = base / "v1.0.0" / sha / "19"
            # Receipts from the other signing mode cannot become an ad-hoc candidate.
            (receipt / "assets").mkdir(parents=True)
            channel = receipt / "non-notarized/assets"
            files = [channel / "Inkpluck-19.dmg", channel / "appcast.xml"]
            with patch.object(release, "api", return_value={"sha": sha}), \
                    patch.object(release, "github_releases", return_value=[draft]), \
                    patch.object(release, "verify_target"), patch.object(release, "snapshot", side_effect=snapshot), \
                    patch.object(release, "signing_identity") as identity, patch.object(release, "notarize") as notarize, \
                    patch.object(release, "run", side_effect=run), patch.object(release, "output", return_value="test-key") as output, \
                    patch.object(release, "archive_and_package", side_effect=archive) as package, \
                    patch.object(release, "verify_channel") as verify, patch.object(release, "stage_draft") as stage:
                release.prepare("1.0.0", False, base, non_notarized=True, local_only=True, expected_commit=sha)
                stage.assert_not_called()
                self.assertEqual([f.read_bytes() for f in files], [b"candidate", b"signed feed"])
                release.prepare("1.0.0", False, base, non_notarized=True, expected_commit=sha)
                identity.assert_not_called()
                notarize.assert_not_called()
                package.assert_called_once()
                self.assertEqual(output.call_args.args[1:], ("--account", "Inkpluck", "-p"))
                self.assertEqual(verify.call_args.args[-2:], (["--account", "Inkpluck"], False))
                self.assertEqual(verify.call_args.kwargs, {"notes": "- First release."})
                self.assertEqual((receipt / "non-notarized/assets/Inkpluck-19.md").read_text(), "- First release.\n")
                stage.assert_called_once_with(draft, "v1.0.0", sha, files)

    def test_expected_commit_rejects_new_main_before_archiving_or_staging(self):
        with patch.object(release, "api", return_value={"sha": "b" * 40}), \
                patch.object(release, "github_releases", return_value=[record("v1.0.0")]), \
                patch.object(release, "snapshot") as snapshot, patch.object(release, "stage_draft") as stage, \
                self.assertRaisesRegex(release.ReleaseError, "differs from expected"):
            release.prepare("1.0.0", False, Path("unused"), non_notarized=True, expected_commit="a" * 40)
        snapshot.assert_not_called()
        stage.assert_not_called()

    def test_local_trial_prints_the_upload_command_with_its_commit(self):
        tried = "a" * 40
        with tempfile.TemporaryDirectory() as directory:
            printed = Trial(tried).prepare(Path(directory), local_only=True)
        self.assertIn(f" Scripts/release 2.0.1 --non-notarized --expected-commit {tried}\n", printed)

    def test_upload_stops_when_main_moved_after_the_trial(self):
        tried, newer = "a" * 40, "b" * 40
        with tempfile.TemporaryDirectory() as directory:
            base, trial = Path(directory), Trial(tried)
            trial.prepare(base, local_only=True)
            # Someone pushes to main while the owner tries the disk image. The build number stays.
            trial.main = newer
            with self.assertRaises(release.ReleaseError) as stop:
                trial.prepare(base)
            self.assertIn(f"made from {tried}, but GitHub main is now at {newer}.", str(stop.exception))
            self.assertIn(f"Scripts/release 2.0.1 --non-notarized --local-only --expected-commit {newer}", str(stop.exception))
            self.assertEqual((trial.archived, trial.staged), ([(tried, 35)], []))
            # Naming the commit builds the newer code for a trial, and then uploads those files.
            trial.prepare(base, local_only=True, expected_commit=newer)
            trial.prepare(base, expected_commit=newer)
            self.assertEqual((trial.archived, trial.staged), ([(tried, 35), (newer, 35)], [("staged", newer)]))

    def test_upload_without_its_commit_takes_the_files_tried_from_main_also_when_older_ones_were_tried(self):
        tried, newer = "a" * 40, "b" * 40
        with tempfile.TemporaryDirectory() as directory:
            base, trial = Path(directory), Trial(tried)
            trial.prepare(base, local_only=True)
            trial.main = newer
            trial.prepare(base, local_only=True, expected_commit=newer)
            # Both commits now have tried files of build 35. Main's own are uploaded, and nothing is built again.
            trial.prepare(base)
            self.assertEqual((trial.archived, trial.staged), ([(tried, 35), (newer, 35)], [("staged", newer)]))

    def test_resuming_a_draft_that_holds_the_files_of_main_needs_no_commit_also_when_older_ones_were_tried(self):
        tried, newer = "a" * 40, "b" * 40
        with tempfile.TemporaryDirectory() as directory:
            base = Path(directory)
            for commit in (tried, newer):
                (base / "v2.0.1" / commit / "35/non-notarized/assets").mkdir(parents=True)
            trial = Trial(newer, draft=dict(record("v2.0.1", build=35), target_commitish=newer))
            trial.prepare(base)
            self.assertEqual((trial.archived, trial.staged), ([], [("staged", newer)]))

    def test_resuming_a_draft_with_files_or_replacing_it_needs_no_commit(self):
        tried, newer = "a" * 40, "b" * 40
        with tempfile.TemporaryDirectory() as directory:
            base = Path(directory)
            for commit in (tried, newer):
                (base / "v2.0.1" / commit / "35/non-notarized/assets").mkdir(parents=True)
            trial = Trial(newer, draft=dict(record("v2.0.1", build=35), target_commitish=tried))
            trial.prepare(base)
            trial.build = 36
            trial.prepare(base, replace=True)
            self.assertEqual((trial.archived, trial.staged), ([(newer, 36)], [("staged", tried), ("replaced", newer)]))

    def test_releasing_md_names_the_commit_in_every_release_command(self):
        guide = (release.ROOT / "RELEASING.md").read_text().splitlines()
        commands = [line for line in guide if line.startswith("Scripts/release ")]
        self.assertEqual(len(commands), 2)
        for command in commands:
            self.assertIn(" --expected-commit ", command)

    def test_releasing_md_keeps_the_trial_of_the_update_away_from_real_history(self):
        after = (release.ROOT / "RELEASING.md").read_text().split("\n## After\n", 1)[1].split("\n## ", 1)[0]
        self.assertIn("a separate macOS user account, or on another Mac, where the new version has never run", after)
        self.assertIn("never in the account that holds your own history", after)

    def test_project_floor_next_number_and_draft_retry(self):
        old = record(build=23, draft=False)
        draft = record("v0.8.2", build=27)
        self.assertEqual(release.release_plan("0.8.1", [], 17), (None, 17))
        self.assertEqual(release.release_plan("0.8.2", [old], 17), (None, 24))
        self.assertEqual(release.release_plan("0.8.2", [old, draft], 17), (draft, 27))

    def test_rejects_public_duplicate_ambiguous_or_out_of_order_versions(self):
        for version, existing in [
            ("0.8.1", [record(draft=False)]),
            ("0.8.1", [record(), record()]),
            ("0.9.0", [record("v0.10.0", build=22)]),
            ("0.8.2", [record(build=25, draft=False), record("v0.8.2", build=24)]),
        ]:
            with self.subTest(version=version, existing=existing), self.assertRaises(release.ReleaseError):
                release.release_plan(version, existing, 17)

    def test_populated_draft_reuses_cached_assets_after_main_advances(self):
        original_sha, main_sha = "a" * 40, "b" * 40
        draft = dict(record(build=17), target_commitish=original_sha)
        github = {"commits/main": {"sha": main_sha}, "releases?per_page=100": [[draft]],
                  f"compare/{original_sha}...{main_sha}?per_page=1": {"merge_base_commit": {"sha": original_sha}}}

        def snapshot(sha, source):
            self.assertEqual(sha, original_sha)
            project = source / "Inkpluck.xcodeproj"
            project.mkdir(parents=True)
            (project / "project.pbxproj").write_text("CURRENT_PROJECT_VERSION = 17;")
            config = source / "Configuration"
            config.mkdir()
            (config / "GitHubRelease.xcconfig").write_text("INKPLUCK_UPDATE_PUBLIC_KEY = test-key\n")
            (source / "CHANGELOG.md").write_text("## 0.8.1\n\n- Faster.\n")

        with tempfile.TemporaryDirectory() as directory:
            base = Path(directory)
            channel = base / "v0.8.1" / original_sha / "17" / "assets"
            channel.mkdir(parents=True)
            with patch.object(release, "api", side_effect=lambda endpoint, *options: github[endpoint]), \
                    patch.object(release, "verify_target") as target, patch.object(release, "snapshot", side_effect=snapshot), \
                    patch.object(release, "signing_identity", return_value=("test-signer", "test-team")), \
                    patch.object(release, "run"), patch.object(release, "output", return_value="test-key"), \
                    patch.object(release, "verify_channel"), patch.object(release, "archive_and_package") as archive, \
                    patch.object(release, "stage_draft", return_value="draft-url") as stage:
                release.prepare("0.8.1", False, base)
            target.assert_called_once_with("v0.8.1", original_sha)
            archive.assert_not_called()
            stage.assert_called_once_with(draft, "v0.8.1", original_sha,
                                          [channel / "Inkpluck-17.dmg", channel / "appcast.xml"])

    def test_refuses_draft_commit_outside_main_history(self):
        original_sha, main_sha = "a" * 40, "b" * 40
        draft = dict(record(build=17), target_commitish=original_sha)
        with patch.object(release, "api", return_value={"merge_base_commit": {"sha": "c" * 40}}) as api, \
                self.assertRaisesRegex(release.ReleaseError, "outside GitHub main's history"):
            release.release_commit(main_sha, draft)
        api.assert_called_once_with(f"compare/{original_sha}...{main_sha}?per_page=1")

    def test_refuses_conflicting_asset_before_upload(self):
        with tempfile.TemporaryDirectory() as directory:
            files = [Path(directory) / name for name in ["Inkpluck-17.dmg", "appcast.xml"]]
            for file in files:
                file.write_bytes(b"example")
            existing = record()
            existing["assets"] = [{"name": "appcast.xml", "digest": "sha256:old", "state": "uploaded"}]
            with patch.object(release, "verify_target"), patch.object(release, "api", return_value=existing), \
                    patch.object(release, "run") as run, self.assertRaises(release.ReleaseError):
                release.stage_draft(existing, "v0.8.1", "old", files)
            run.assert_not_called()

    def test_resume_uploads_only_the_missing_asset_to_the_verified_id(self):
        with tempfile.TemporaryDirectory() as directory:
            dmg, feed = [Path(directory) / name for name in ("Inkpluck-17.dmg", "appcast.xml")]
            dmg.write_bytes(b"installer")
            feed.write_bytes(b"feed")
            installer = dict(name=dmg.name, digest="sha256:" + release.digest(dmg), state="uploaded")
            appcast = dict(name=feed.name, digest="sha256:" + release.digest(feed), state="uploaded")
            copy = dict(installer, name="Inkpluck.dmg")
            for missing, present, name, file, kind in [
                (appcast, [installer, copy], "appcast.xml", feed, "application/xml"),
                (copy, [installer, appcast], "Inkpluck.dmg", dmg, "application/octet-stream"),
            ]:
                partial = dict(record(), assets=present)
                complete = dict(partial, assets=present + [missing], html_url="draft-url")
                with self.subTest(missing=name), patch.object(release, "verify_target"), patch.object(release, "run") as run, \
                        patch.object(release, "api", side_effect=[partial, complete]) as api:
                    self.assertEqual(release.stage_draft(partial, "v0.8.1", "old", [dmg, feed]), "draft-url")
                self.assertEqual([entry.args for entry in api.call_args_list], [("releases/42",), ("releases/42",)])
                run.assert_called_once_with(
                    "gh", "api", "--hostname", "github.com",
                    f"https://uploads.github.com/repos/Genesis3800/inkpluck/releases/42/assets?name={name}",
                    "-X", "POST", "--input", file, "-H", f"Content-Type: {kind}", "--silent",
                )

    def test_stage_draft_refuses_a_different_website_copy_before_any_upload(self):
        with tempfile.TemporaryDirectory() as directory:
            dmg, feed = [Path(directory) / name for name in ("Inkpluck-17.dmg", "appcast.xml")]
            dmg.write_bytes(b"installer")
            feed.write_bytes(b"feed")
            installer = dict(name=dmg.name, digest="sha256:" + release.digest(dmg), state="uploaded")
            draft = dict(record(), assets=[installer, dict(name="Inkpluck.dmg", digest="sha256:other", state="uploaded")])
            with patch.object(release, "verify_target"), patch.object(release, "api", return_value=draft), \
                    patch.object(release, "run") as run, self.assertRaisesRegex(release.ReleaseError, "Inkpluck.dmg"):
                release.stage_draft(draft, "v0.8.1", "old", [dmg, feed])
            run.assert_not_called()

    def test_asset_files_add_the_website_copy_of_the_installer_only(self):
        dmg, feed = Path("Inkpluck-17.dmg"), Path("appcast.xml")
        self.assertEqual(release.asset_files([dmg, feed]), {"Inkpluck-17.dmg": dmg, "appcast.xml": feed, "Inkpluck.dmg": dmg})
        self.assertEqual(release.asset_files([feed]), {"appcast.xml": feed})
        self.assertEqual(release.asset_files([]), {})
        with self.assertRaisesRegex(release.ReleaseError, "one installer"):
            release.asset_files([dmg, Path("Inkpluck-18.dmg")])

    def test_new_draft_survives_an_interruption_at_every_github_write(self):
        with tempfile.TemporaryDirectory() as directory:
            dmg, feed = [Path(directory) / name for name in ("Inkpluck-17.dmg", "appcast.xml")]
            dmg.write_bytes(b"installer")
            feed.write_bytes(b"feed")
            final = {dmg.name: "sha256:" + release.digest(dmg), feed.name: "sha256:" + release.digest(feed),
                     "Inkpluck.dmg": "sha256:" + release.digest(dmg)}
            stop_after = 0
            while True:
                github = Draft({}, stop_after)
                github.target = "new"
                with self.subTest(stop_after=stop_after), patch.object(release, "verify_target"), \
                        patch.object(release, "api", side_effect=github.api), patch.object(release, "run", side_effect=github.run):
                    try:
                        release.stage_draft(github.release(), "v1.0.0", "new", [dmg, feed])
                        interrupted = False
                    except InterruptedError:
                        interrupted = True
                        # The website's copy never arrives before its installer.
                        self.assertTrue("Inkpluck.dmg" not in github.assets or dmg.name in github.assets)
                        github.remaining = None
                        release.stage_draft(github.release(), "v1.0.0", "new", [dmg, feed])
                self.assertEqual(github.assets, final)
                if not interrupted:
                    break
                stop_after += 1
            self.assertEqual(stop_after, 3)

    def test_build_numbers_ignore_the_website_copy(self):
        published = dict(record("v1.0.0", draft=False), assets=[{"name": "Inkpluck-33.dmg"}, {"name": "Inkpluck.dmg"}])
        self.assertEqual(release.release_plan("1.0.1", [published], 33), (None, 34))
        draft = dict(record("v1.0.1"), assets=[{"name": "Inkpluck-34.dmg"}, {"name": "Inkpluck.dmg"}])
        self.assertEqual(release.release_plan("1.0.1", [published, draft], 33), (draft, 34))
        self.assertEqual(release.release_plan("1.0.1", [published, draft], 35, replace=True), (draft, 35))

    def test_refuses_wrong_id_or_tag_before_upload(self):
        existing = record()
        for current in (dict(existing, id=43), dict(existing, tag_name="v0.8.2")):
            with self.subTest(current=current), patch.object(release, "verify_target"), \
                    patch.object(release, "api", return_value=current) as api, patch.object(release, "run") as run, \
                    self.assertRaises(release.ReleaseError):
                release.stage_draft(existing, "v0.8.1", "old", [])
            api.assert_called_once_with("releases/42")
            run.assert_not_called()

    def test_explains_interrupted_empty_upload_without_changing_the_draft(self):
        draft = record()
        draft["assets"] = [dict(name="appcast.xml", state="starter", size=0, digest=None)]
        with self.assertRaisesRegex(release.ReleaseError, "Remove that empty asset"):
            release.verified_assets(draft, {"appcast.xml": "sha256:expected"})
        draft["assets"] = [dict(name="Inkpluck.dmg", state="starter", size=0, digest=None)]
        with self.assertRaisesRegex(release.ReleaseError, "empty upload for Inkpluck.dmg"):
            release.verified_assets(draft, {"Inkpluck-17.dmg": "sha256:expected", "Inkpluck.dmg": "sha256:expected"})

    def test_refuses_to_retarget_public_or_populated_release(self):
        for existing in [record(draft=False), record(build=17)]:
            with patch.object(release, "verify_target"), patch.object(release, "api", return_value=existing) as api, \
                    self.assertRaises(release.ReleaseError):
                release.stage_draft(existing, "v0.8.1", "new", [])
            api.assert_called_once_with("releases/42")

    def test_retarget_preserves_proposed_tag_on_github(self):
        old = record()
        new = dict(old, target_commitish="new", html_url="draft-url")
        with patch.object(release, "verify_target"), patch.object(release, "api", side_effect=[old, new]) as api:
            self.assertEqual(release.stage_draft(old, "v0.8.1", "new", []), "draft-url")
        api.assert_any_call("releases/42", "-X", "PATCH", "-f", "tag_name=v0.8.1",
                            "-f", "target_commitish=new")

    def test_replacement_survives_an_interruption_at_every_github_write(self):
        with tempfile.TemporaryDirectory() as directory:
            dmg, feed = [Path(directory) / name for name in ("Inkpluck-26.dmg", "appcast.xml")]
            dmg.write_bytes(b"new installer")
            feed.write_bytes(b"new feed")
            new = {file.name: "sha256:" + release.digest(file) for file in (dmg, feed)}
            for start, writes in (({}, 8), ({"Inkpluck.dmg": "sha256:old-installer"}, 9)):
                stop_after = 0
                while True:
                    github = Draft({"Inkpluck-25.dmg": "sha256:old-installer", "appcast.xml": "sha256:old-feed", **start},
                                   stop_after)
                    with self.subTest(start=start, stop_after=stop_after), patch.object(release, "verify_target"), \
                            patch.object(release, "api", side_effect=github.api), patch.object(release, "run", side_effect=github.run):
                        try:
                            release.replace_draft(github.release(), "v1.0.0", "new", [dmg, feed])
                            interrupted = False
                        except InterruptedError:
                            interrupted = True
                            # At least one complete old or new pair must still be in the draft.
                            kept = set(github.assets.values())
                            self.assertTrue({"sha256:old-installer", "sha256:old-feed"} <= kept or set(new.values()) <= kept)
                            # The website's copy is missing or a copy of an installer that is still in the draft.
                            installers = {value for name, value in github.assets.items() if name.startswith("Inkpluck-")}
                            self.assertTrue("Inkpluck.dmg" not in github.assets or github.assets["Inkpluck.dmg"] in installers)
                            github.remaining = None
                            release.replace_draft(github.release(), "v1.0.0", "new", [dmg, feed])
                    self.assertEqual(github.assets, dict(new, **{"Inkpluck.dmg": new[dmg.name]}))
                    self.assertEqual(github.target, "new")
                    if not interrupted:
                        break
                    stop_after += 1
                self.assertEqual(stop_after, writes)

    def test_replacement_refuses_public_releases_and_reused_build_numbers(self):
        with tempfile.TemporaryDirectory() as directory:
            dmg = Path(directory) / "Inkpluck-26.dmg"
            dmg.write_bytes(b"different installer")
            for changes, message in [({"draft": False}, "no longer the expected draft"), ({}, "Raise the build number")]:
                github = Draft({"Inkpluck-26.dmg": "sha256:other"})
                original = github.release
                github.release = lambda: dict(original(), **changes)
                with self.subTest(message=message), patch.object(release, "verify_target"), \
                        patch.object(release, "api", side_effect=github.api), \
                        patch.object(release, "run", side_effect=github.run) as run, \
                        self.assertRaisesRegex(release.ReleaseError, message):
                    release.replace_draft(github.release(), "v1.0.0", "new", [dmg])
                run.assert_not_called()

    def test_replacement_keeps_a_newer_installer_that_arrives_before_cleanup(self):
        with tempfile.TemporaryDirectory() as directory:
            dmg, feed = [Path(directory) / name for name in ("Inkpluck-26.dmg", "appcast.xml")]
            dmg.write_bytes(b"new installer")
            feed.write_bytes(b"new feed")
            github = Draft({"Inkpluck-25.dmg": "sha256:old-installer", "appcast.xml": "sha256:old-feed"})
            original = github.api

            def concurrent_upload(endpoint, *options):
                response = original(endpoint, *options)
                if endpoint == "releases/42" and options:
                    github.assets["Inkpluck-27.dmg"] = "sha256:newer-installer"
                return response

            with patch.object(release, "verify_target"), patch.object(release, "api", side_effect=concurrent_upload), \
                    patch.object(release, "run", side_effect=github.run), self.assertRaisesRegex(release.ReleaseError, "newer installer"):
                release.replace_draft(github.release(), "v1.0.0", "new", [dmg, feed])
            self.assertEqual(github.assets["Inkpluck-27.dmg"], "sha256:newer-installer")
            self.assertIn("Inkpluck-25.dmg", github.assets)

    def test_replacement_preserves_a_foreign_feed_or_new_draft_target(self):
        with tempfile.TemporaryDirectory() as directory:
            dmg, feed = [Path(directory) / name for name in ("Inkpluck-26.dmg", "appcast.xml")]
            dmg.write_bytes(b"new installer")
            feed.write_bytes(b"new feed")
            for change in ("appcast-new.xml", "appcast.xml", "Inkpluck.dmg", "Inkpluck.dmg at the start", "target"):
                github = Draft({"Inkpluck-25.dmg": "sha256:old-installer", "appcast.xml": "sha256:old-feed"})
                if change == "Inkpluck.dmg at the start":
                    github.assets["Inkpluck.dmg"] = "sha256:someone-else"
                before = github.release()
                if change == "target":
                    github.target = "someone-else"
                elif change != "Inkpluck.dmg at the start":
                    github.assets[change] = "sha256:someone-else"
                with self.subTest(change=change), patch.object(release, "verify_target"), \
                        patch.object(release, "api", side_effect=github.api), patch.object(release, "run") as run, \
                        self.assertRaises(release.ReleaseError):
                    release.replace_draft(before, "v1.0.0", "new", [dmg, feed])
                run.assert_not_called()

    def test_replacement_needs_a_build_number_at_least_as_new_as_the_draft(self):
        draft = record("v1.0.0", build=25)
        self.assertEqual(release.release_plan("1.0.0", [draft], 26, replace=True), (draft, 26))
        resumed = dict(draft, assets=[{"name": "Inkpluck-25.dmg"}, {"name": "Inkpluck-26.dmg"}])
        self.assertEqual(release.release_plan("1.0.0", [resumed], 26, replace=True), (resumed, 26))
        with self.assertRaisesRegex(release.ReleaseError, "above 25"):
            release.release_plan("1.0.0", [draft], 24, replace=True)

    def test_notary_retry_reuses_submission_and_detects_changed_payload(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            dmg = root / "input.dmg"
            dmg.write_bytes(b"unmodified")
            submitted = []
            def apple(*args):
                if args[2] == "submit":
                    submitted.append(args)
                    return '{"id":"opaque-id"}'
                self.assertEqual(args[2:4], ("log", "opaque-id"))
                return '{"status":"Accepted"}'
            accepted = CompletedProcess([], 0, '{"id":"opaque-id","status":"Accepted"}')
            with patch.object(release, "output", side_effect=apple), \
                    patch.object(release.subprocess, "run", return_value=accepted):
                release.notarize(dmg, root, "test-profile")
                release.notarize(dmg, root, "test-profile")
                dmg.write_bytes(b"changed")
                with self.assertRaises(release.ReleaseError):
                    release.notarize(dmg, root, "test-profile")
            self.assertEqual(len(submitted), 1)
            self.assertEqual(json.loads((root / "notary-log.json").read_text())["status"], "Accepted")

    def test_rejection_keeps_log_and_blocks_stapling(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            dmg = root / "input.dmg"
            dmg.write_bytes(b"rejected")
            invalid = CompletedProcess([], 1, '{"status":"Invalid"}')
            with patch.object(release, "output", side_effect=['{"id":"opaque-id"}', '{"issues":["test"]}']), \
                    patch.object(release.subprocess, "run", return_value=invalid), \
                    self.assertRaisesRegex(release.ReleaseError, "Invalid"):
                release.notarize(dmg, root, "test-profile")
            self.assertTrue((root / "notary-log.json").is_file())


class CompatibilityChecks(unittest.TestCase):
    def test_finder_and_executable_require_macos_26(self):
        check = runpy.run_path(str(release.ROOT / "Scripts/check-release"))["check_minimum_macos"]
        for plist, binary in [("26.0", "26.0"), ("26.0.0", "26.0")]:
            check({"LSMinimumSystemVersion": plist}, f" platform MACOS\n    minos {binary}\n")
        with self.assertRaises(SystemExit):
            check({"LSMinimumSystemVersion": "26.0"}, " platform IOS\n    minos 26.0\n")
        for plist, binary in [(None, "26.0"), ("15.0", "26.0"), ("26.0", "15.0"), ("26.0", "27.0")]:
            with self.subTest(plist=plist, binary=binary), self.assertRaises(SystemExit):
                check({"LSMinimumSystemVersion": plist}, f" platform MACOS\n    minos {binary}\n")


class ReleaseNotesChecks(unittest.TestCase):
    def test_release_notes_come_from_the_version_entry(self):
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory)
            (source / "CHANGELOG.md").write_text("<!--\n## 1.0.1\n- Only for maintainers.\n-->\n# What’s New\nEvery Inkpluck release, newest first.\n\n"
                                                 "## 1.0.10\n\n- Not this one.\n\n---\n\n"
                                                 "## 1.0.1 · Build 31 · 18 December 2026\n\n- Faster.\n- Fixed a [crash](https://example.com).\n\n"
                                                 "---\n\n## 1.0.0\n\n- First release.\n")
            self.assertEqual(release.release_notes(source, "1.0.1"), "- Faster.\n- Fixed a [crash](https://example.com).")
            self.assertEqual(release.release_notes(source, "1.0.0"), "- First release.")
            with self.assertRaisesRegex(release.ReleaseError, "no entry for 1.0.2"):
                release.release_notes(source, "1.0.2")
            (source / "CHANGELOG.md").write_text("## 1.0.2\n\nWords without bullets.\n")
            with self.assertRaisesRegex(release.ReleaseError, "no bullet points"):
                release.release_notes(source, "1.0.2")

    def test_feed_must_embed_this_release_s_notes(self):
        def feed(extra, description='<description sparkle:format="markdown"><![CDATA[- First release.\n]]></description>'):
            return (f'<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel><item>'
                    f'<sparkle:version>19</sparkle:version><sparkle:shortVersionString>1.0.0</sparkle:shortVersionString>'
                    f'<sparkle:minimumSystemVersion>26.0</sparkle:minimumSystemVersion>'
                    f'<sparkle:fullReleaseNotesLink>{release.DOWNLOADS}</sparkle:fullReleaseNotesLink>{extra}{description}'
                    f'<enclosure url="{release.DOWNLOADS}/download/v1.0.0/Inkpluck-19.dmg" length="9" sparkle:edSignature="s"/>'
                    f'</item></channel></rss>')
        with tempfile.TemporaryDirectory() as directory, patch.object(release, "run"):
            channel = Path(directory)
            (channel / "Inkpluck-19.dmg").write_bytes(b"candidate")
            (channel / "appcast.xml").write_text(feed(""))
            release.verify_channel(channel, "1.0.0", 19, Path("tools"), [], False, notes="- First release.")
            with self.assertRaisesRegex(release.ReleaseError, "differ from CHANGELOG"):
                release.verify_channel(channel, "1.0.0", 19, Path("tools"), [], False, notes="- Something else.")
            (channel / "appcast.xml").write_text(feed("").replace(">26.0<", ">15.0<"))
            with self.assertRaisesRegex(release.ReleaseError, "minimum macOS version"):
                release.verify_channel(channel, "1.0.0", 19, Path("tools"), [], False, notes="- First release.")
            (channel / "appcast.xml").write_text(feed("<sparkle:releaseNotesLink>https://example.com</sparkle:releaseNotesLink>"))
            with self.assertRaisesRegex(release.ReleaseError, "instead of embedding"):
                release.verify_channel(channel, "1.0.0", 19, Path("tools"), [], False, notes="- First release.")
            (channel / "appcast.xml").write_text(feed("", description=""))
            with self.assertRaisesRegex(release.ReleaseError, "differ from CHANGELOG"):
                release.verify_channel(channel, "1.0.0", 19, Path("tools"), [], False, notes="- First release.")


if __name__ == "__main__":
    unittest.main()
