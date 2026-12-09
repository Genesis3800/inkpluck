"""Regression checks for the release command's version policy, Apple receipts and draft boundaries."""
from importlib.machinery import SourceFileLoader
from importlib.util import module_from_spec, spec_from_loader
import json
from pathlib import Path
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


class ReleaseChecks(unittest.TestCase):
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
            partial = dict(record(), assets=[installer])
            complete = dict(partial, assets=[installer, appcast], html_url="draft-url")
            with patch.object(release, "verify_target"), patch.object(release, "run") as run, \
                    patch.object(release, "api", side_effect=[partial, complete]) as api:
                self.assertEqual(release.stage_draft(partial, "v0.8.1", "old", [dmg, feed]), "draft-url")
            self.assertEqual([entry.args for entry in api.call_args_list], [("releases/42",), ("releases/42",)])
            run.assert_called_once_with(
                "gh", "api", "--hostname", "github.com",
                "https://uploads.github.com/repos/Genesis3800/inkpluck/releases/42/assets?name=appcast.xml",
                "-X", "POST", "--input", feed, "-H", "Content-Type: application/xml", "--silent",
            )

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


if __name__ == "__main__":
    unittest.main()
