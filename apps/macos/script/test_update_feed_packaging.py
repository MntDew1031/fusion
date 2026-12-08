#!/usr/bin/env python3
"""Exercise release feed stamping with synthetic packaging contracts and plists."""
from pathlib import Path
import plistlib
import re
import json
import os
import subprocess
import tempfile
import unittest

APP = Path(__file__).resolve().parent.parent
PRIVATE = "https://private-gitea.example.invalid/api/v1/repos/owner/fusion/releases/latest"
PUBLIC = "https://updates.example.invalid/fusion-macos-update.json"
GITHUB_REPO = "https://github.com/MntDew1031/fusion"
GITHUB_FEED = f"{GITHUB_REPO}/releases/latest/download/fusion-macos-update.json"
VERSION = "1.0.0"
BUILD = "466"


class UpdateFeedPackagingTests(unittest.TestCase):
    def configured_url(self):
        values = re.findall(r'^FUSION_UPDATE_FEED_URL="([^"]+)"$',
                            (APP / "Support/Packaging.conf").read_text(), re.MULTILINE)
        self.assertEqual(len(values), 1)
        return values[0]

    def fixture_contract(self, configured_url, owner):
        source = (APP / "Support/Packaging.conf").read_text()
        if configured_url == self.configured_url() and owner is None:
            return source
        source = source.replace(f'FUSION_UPDATE_FEED_URL="{self.configured_url()}"',
                                f'FUSION_UPDATE_FEED_URL="{configured_url}"')
        if owner is None:
            owner = GITHUB_REPO.split("/")[3]
        source = re.sub(r"(?m)^FUSION_GITHUB_OWNER=.*\n", "", source)
        return source + f'FUSION_GITHUB_OWNER="{owner}"\n'

    def stamp(self, configured_url, profile=None, owner=None):
        with tempfile.TemporaryDirectory(prefix="fusion-feed-packaging-") as temporary:
            root = Path(temporary)
            (root / "Support").mkdir()
            (root / "script").mkdir()
            contract = self.fixture_contract(configured_url, owner)
            (root / "Support/Packaging.conf").write_text(contract)
            (root / "script/packaging_common.sh").write_bytes((APP / "script/packaging_common.sh").read_bytes())
            plist = root / "Info.plist"
            plist.write_bytes((APP / "Support/Info.plist").read_bytes())
            result = subprocess.run(["/bin/bash", "-c", 'source "$1"; freeze_packaging_contract; stamp_update_feed_plist "$2"',
                                     "feed-fixture", str(root / "script/packaging_common.sh"), str(plist)],
                                    text=True, capture_output=True,
                                    env={**os.environ, "FUSION_RELEASE_PROFILE": profile if profile is not None else "private"})
            return result, plistlib.loads(plist.read_bytes())

    def test_private_feed_is_stamped_exactly(self):
        result, info = self.stamp(PRIVATE)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(info["FusionUpdateFeedURL"], PRIVATE)

    def test_checked_in_setting_roundtrips_without_an_override(self):
        configured = self.configured_url()
        result, info = self.stamp(configured)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(info["FusionUpdateFeedURL"], configured)

    def test_unstamped_plist_keeps_existing_bundle_contract(self):
        with tempfile.TemporaryDirectory(prefix="fusion-feed-legacy-") as temporary:
            plist = Path(temporary) / "Info.plist"
            info = plistlib.loads((APP / "Support/Info.plist").read_bytes())
            del info["FusionUpdateFeedURL"]
            plist.write_bytes(plistlib.dumps(info))
            result = subprocess.run(["/bin/bash", "-c", 'source "$1"; freeze_packaging_contract; verify_packaging_plist "$2"',
                                     "feed-fixture", str(APP / "script/packaging_common.sh"), str(plist)],
                                    text=True, capture_output=True)
            self.assertEqual(result.returncode, 0, result.stderr)

    def test_public_feed_is_stamped_without_private_fallback(self):
        result, info = self.stamp(PUBLIC)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(info["FusionUpdateFeedURL"], PUBLIC)
        self.assertNotIn("example-nas-scale", repr(info))

    def test_public_profile_stamps_github_release_manifest(self):
        result, info = self.stamp(self.configured_url(), profile="public")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(info["FusionUpdateFeedURL"], GITHUB_FEED)

    def test_public_profile_accepts_real_owner_and_rejects_invalid_owner(self):
        result, info = self.stamp(PRIVATE, profile="public", owner="fusion-dev")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(info["FusionUpdateFeedURL"], GITHUB_FEED.replace(GITHUB_REPO, "https://github.com/fusion-dev/fusion"))
        for owner in ["", "-owner", "owner-", "owner.name", "owner/name", "owner--name", "a" * 40]:
            with self.subTest(owner=owner):
                result, info = self.stamp(PRIVATE, profile="public", owner=owner)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(info["FusionUpdateFeedURL"], "FUSION_UPDATE_FEED_URL_BUILD_PLACEHOLDER")

    def test_unknown_profile_fails_before_stamping(self):
        for profile in ("", "beta"):
            with self.subTest(profile=profile):
                result, info = self.stamp(PRIVATE, profile=profile)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(info["FusionUpdateFeedURL"], "FUSION_UPDATE_FEED_URL_BUILD_PLACEHOLDER")

    def test_profile_stamps_only_the_update_feed_key(self):
        private_result, private_info = self.stamp(self.configured_url())
        public_result, public_info = self.stamp(self.configured_url(), profile="public")
        self.assertEqual(private_result.returncode, 0, private_result.stderr)
        self.assertEqual(public_result.returncode, 0, public_result.stderr)
        private_info.pop("FusionUpdateFeedURL")
        public_info.pop("FusionUpdateFeedURL")
        self.assertEqual(private_info, public_info)

    def test_malformed_feed_is_rejected_before_stamping(self):
        for value in ["https:///fusion-macos-update.json",
                      "https://updates.example.invalid:bad/fusion-macos-update.json",
                      "https://updates.example.invalid/other/releases/latest",
                      "https://updates.example.invalid/./fusion-macos-update.json",
                      "https://updates.example.invalid/../fusion-macos-update.json",
                      "HTTPS://updates.example.invalid/fusion-macos-update.json",
                      "https://updates.example.invalid/fusion-macos-update.json?",
                      "https://updates.example.invalid/fusion-macos-update.json#",
                      "http://updates.example.invalid/fusion-macos-update.json"]:
            with self.subTest(value=value):
                result, info = self.stamp(value)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(info["FusionUpdateFeedURL"], "FUSION_UPDATE_FEED_URL_BUILD_PLACEHOLDER")

    def generate(self, configured_url, plist_state="valid", profile="private", owner=None,
                 manifest_profile=None):
        with tempfile.TemporaryDirectory(prefix="fusion-feed-manifest-", dir="/private/tmp") as temporary:
            root = Path(temporary)
            (root / "Support").mkdir()
            (root / "script").mkdir()
            contract = self.fixture_contract(configured_url, owner)
            (root / "Support/Packaging.conf").write_text(contract)
            for name in ["packaging_common.sh", "create_update_manifest.sh"]:
                (root / "script" / name).write_bytes((APP / "script" / name).read_bytes())
            app_plist = root / "Fusion.app/Contents/Info.plist"
            app_plist.parent.mkdir(parents=True)
            app_plist.write_bytes((APP / "Support/Info.plist").read_bytes())
            stamped = subprocess.run(["/bin/bash", "-c", 'source "$1"; freeze_packaging_contract; stamp_update_feed_plist "$2"',
                                      "feed-fixture", str(root / "script/packaging_common.sh"), str(app_plist)],
                                     text=True, capture_output=True,
                                     env={**os.environ, "FUSION_RELEASE_PROFILE": profile})
            self.assertEqual(stamped.returncode, 0, stamped.stderr)
            if plist_state != "valid":
                info = plistlib.loads(app_plist.read_bytes())
                if plist_state == "missing":
                    del info["FusionUpdateFeedURL"]
                elif plist_state == "integer":
                    info["FusionUpdateFeedURL"] = 7
                elif plist_state == "placeholder":
                    info["FusionUpdateFeedURL"] = "FUSION_UPDATE_FEED_URL_BUILD_PLACEHOLDER"
                else:
                    info["FusionUpdateFeedURL"] = PUBLIC if profile == "public" or configured_url == PRIVATE else PRIVATE
                app_plist.write_bytes(plistlib.dumps(info))
            dmg = root / f"Fusion-{VERSION}.dmg"
            dmg.write_bytes(b"synthetic-dmg")
            result = subprocess.run(["/bin/bash", str(root / "script/create_update_manifest.sh"),
                                     "--app", str(app_plist.parent.parent), "--dmg", str(dmg),
                                     "--release-notes", "Synthetic release"],
                                    text=True, capture_output=True,
                                    env={**os.environ, "FUSION_RELEASE_PROFILE": manifest_profile or profile})
            manifest = dmg.parent / "fusion-macos-update.json"
            return result, json.loads(manifest.read_text()) if manifest.exists() else None

    def test_manifest_generator_preserves_gitea_asset_path(self):
        result, manifest = self.generate(PRIVATE)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(manifest["dmg_url"],
                         f"https://private-gitea.example.invalid/owner/fusion/releases/download/fusion-{VERSION}-{BUILD}/Fusion-{VERSION}.dmg")

    def test_manifest_generator_uses_public_sibling_asset(self):
        result, manifest = self.generate(PUBLIC)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(manifest["dmg_url"], f"https://updates.example.invalid/Fusion-{VERSION}.dmg")

    def test_public_manifest_uses_tagged_github_asset(self):
        result, manifest = self.generate(self.configured_url(), profile="public")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(manifest["dmg_url"],
                         f"{GITHUB_REPO}/releases/download/fusion-{VERSION}-{BUILD}/Fusion-{VERSION}.dmg")
        self.assertEqual(manifest["version"], VERSION)
        self.assertEqual(manifest["build"], int(BUILD))

    def test_staged_updater_contract_omits_both_feed_inputs_for_every_profile(self):
        results = []
        for profile in ("private", "public"):
            with tempfile.TemporaryDirectory(prefix="fusion-updater-contract-", dir="/private/tmp") as temporary:
                root = Path(temporary)
                destination = root / "Packaging.conf"
                command = 'source "$1"; freeze_packaging_contract; stage_updater_packaging_contract "$2"'
                result = subprocess.run(["/bin/bash", "-c", command, "feed-fixture",
                                         str(APP / "script/packaging_common.sh"), str(destination)],
                                        text=True, capture_output=True,
                                        env={**os.environ, "FUSION_RELEASE_PROFILE": profile})
                self.assertEqual(result.returncode, 0, result.stderr)
                content = destination.read_bytes()
                self.assertNotIn(b"example-nas-scale", content)
                self.assertNotIn(b"FUSION_UPDATE_FEED_URL", content)
                self.assertNotIn(b"FUSION_GITHUB_OWNER", content)
                results.append(content)
        self.assertEqual(results[0], results[1])

    def test_manifest_generator_rejects_unfinished_or_wrong_packaged_feed(self):
        for url in [PRIVATE, PUBLIC]:
            for state in ["missing", "integer", "placeholder", "mismatched"]:
                with self.subTest(url=url, state=state):
                    result, manifest = self.generate(url, plist_state=state)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIsNone(manifest)

    def test_manifest_generator_rejects_a_different_release_profile(self):
        for app_profile, manifest_profile in (("public", "private"), ("private", "public")):
            with self.subTest(app_profile=app_profile):
                result, manifest = self.generate(PRIVATE, profile=app_profile,
                                                 manifest_profile=manifest_profile)
                self.assertNotEqual(result.returncode, 0)
                self.assertIsNone(manifest)


if __name__ == "__main__":
    unittest.main()
