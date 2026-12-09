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

    def test_refuses_to_retarget_public_or_populated_release(self):
        for existing in [record(draft=False), record(build=17)]:
            with patch.object(release, "verify_target"), patch.object(release, "api", return_value=existing) as api, \
                    self.assertRaises(release.ReleaseError):
                release.stage_draft(existing, "v0.8.1", "new", [])
            api.assert_called_once_with("releases/42")

    def test_retarget_preserves_proposed_tag_on_github(self):
        old = record()
        new = dict(old, target_commitish="new", html_url="draft-url")
        with patch.object(release, "verify_target"), patch.object(release, "api", side_effect=[old, new, new]) as api:
            self.assertEqual(release.stage_draft(old, "v0.8.1", "new", []), "draft-url")
        api.assert_any_call("releases/42", "-X", "PATCH", "-f", "tag_name=v0.8.1",
                            "-f", "target_commitish=new", "-F", "draft=true")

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
