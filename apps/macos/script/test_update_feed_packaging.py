#!/usr/bin/env python3
"""Exercise exact GitHub feed stamping with synthetic contracts and plists."""
from pathlib import Path
import json
import os
import plistlib
import re
import shutil
import subprocess
import tempfile
import unittest

APP = Path(__file__).resolve().parent.parent
SCRATCH = APP / ".build" / "update-feed-packaging-tests"
OWNER = "fusion-dev"
VERSION = "1.0.0"
BUILD = "536"
PLACEHOLDER = "FUSION_UPDATE_FEED_URL_BUILD_PLACEHOLDER"
DEV_INPUT = "FUSION_DEVELOPER_UPDATE_FEED_URL"


def stable(owner=OWNER):
    return f"https://github.com/{owner}/fusion/releases/latest/download/fusion-macos-update.json"


def beta(owner=OWNER):
    return f"https://github.com/{owner}/fusion/releases/download/macos-beta-latest/fusion-macos-update.json"



def checked_in_owner(contract):
    match = re.search(r'^FUSION_UPDATE_FEED_URL="https://github\.com/([A-Za-z0-9-]+)/fusion/releases/latest/download/fusion-macos-update\.json"$',
                      contract, re.MULTILINE)
    if match is None:
        raise ValueError('Missing GitHub Stable feed in the packaging contract')
    return match.group(1)


class UpdateFeedPackagingTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        SCRATCH.mkdir(parents=True, exist_ok=True)

    def fixture(self, root, owner=OWNER, stable_url=None, beta_url=None):
        (root / "Support").mkdir()
        (root / "script").mkdir()
        contract = (APP / "Support/Packaging.conf").read_text()
        contract = contract.replace(checked_in_owner(contract), owner)
        if stable_url is not None:
            contract = contract.replace(stable(owner), stable_url)
        if beta_url is not None:
            contract = contract.replace(beta(owner), beta_url)
        (root / "Support/Packaging.conf").write_text(contract)
        for name in ("packaging_common.sh", "packaging_update_feeds.sh", "create_update_manifest.sh", "verify_release_build.py"):
            shutil.copy2(APP / "script" / name, root / "script" / name)
        plist = root / "Info.plist"
        shutil.copy2(APP / "Support/Info.plist", plist)
        return plist

    def run_shell(self, root, command, *args, profile="private", developer=None):
        env = {key: value for key, value in os.environ.items() if key != DEV_INPUT}
        env["FUSION_RELEASE_PROFILE"] = profile
        if developer is not None:
            env[DEV_INPUT] = developer
        return subprocess.run(["/bin/bash", "-c", f'source "$1"; freeze_packaging_contract; {command}',
                               "feed-fixture", str(root / "script/packaging_common.sh"), *map(str, args)],
                              capture_output=True, text=True, env=env)

    def stamp(self, root, plist, profile="private", developer=None):
        return self.run_shell(root, 'stamp_update_feed_plist "$2"', plist, profile=profile,
                              developer=developer)

    def test_checked_in_contract_has_exact_github_channels(self):
        values = (APP / "Support/Packaging.conf").read_text()
        owner = "https://github.com/MntDew1031/fusion".split("/")[-2]
        self.assertIn(f'FUSION_UPDATE_FEED_URL="{stable(owner)}"', values)
        self.assertIn(f'FUSION_BETA_UPDATE_FEED_URL="{beta(owner)}"', values)
        self.assertNotIn("example-nas-scale", values)

    def test_both_flavors_stamp_stable_and_beta_by_default(self):
        for profile in ("private", "public"):
            with self.subTest(profile=profile), tempfile.TemporaryDirectory(dir=SCRATCH) as temporary:
                root = Path(temporary)
                plist = self.fixture(root)
                result = self.stamp(root, plist, profile=profile)
                self.assertEqual(result.returncode, 0, result.stderr)
                info = plistlib.loads(plist.read_bytes())
                self.assertEqual(info["FusionUpdateFeedURL"], stable())
                self.assertEqual(info["FusionBetaUpdateFeedURL"], beta())
                self.assertEqual(info["FusionUpdateGitHubOwner"], OWNER)
                self.assertNotIn("FusionDeveloperUpdateFeedURL", info)
                self.assertNotIn("example-nas-scale", repr(info))

    def test_owner_changes_both_channels_together(self):
        with tempfile.TemporaryDirectory(dir=SCRATCH) as temporary:
            root = Path(temporary)
            plist = self.fixture(root, owner="another-owner")
            result = self.stamp(root, plist)
            self.assertEqual(result.returncode, 0, result.stderr)
            info = plistlib.loads(plist.read_bytes())
            self.assertEqual(info["FusionUpdateFeedURL"], stable("another-owner"))
            self.assertEqual(info["FusionBetaUpdateFeedURL"], beta("another-owner"))
            self.assertEqual(info["FusionUpdateGitHubOwner"], "another-owner")

    def test_wrong_stable_url_fails_before_stamping(self):
        for url in ("https://updates.example.invalid/fusion-macos-update.json",
                    stable().replace("fusion/releases", "other/releases"),
                    stable().replace("https://", "http://"),
                    stable().replace("fusion-macos-update.json", "other.json"),
                    stable().replace("fusion-dev", "different-owner")):
            with self.subTest(url=url), tempfile.TemporaryDirectory(dir=SCRATCH) as temporary:
                root = Path(temporary)
                plist = self.fixture(root, stable_url=url)
                result = self.stamp(root, plist)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(plistlib.loads(plist.read_bytes())["FusionUpdateFeedURL"], PLACEHOLDER)

    def test_wrong_beta_url_fails_before_stamping(self):
        for url in ("", "https://updates.example.invalid/fusion-macos-update.json",
                    beta().replace("macos-beta-latest", "other"),
                    beta().replace("fusion-dev", "different-owner"),
                    beta().replace("https://", "http://")):
            with self.subTest(url=url), tempfile.TemporaryDirectory(dir=SCRATCH) as temporary:
                root = Path(temporary)
                plist = self.fixture(root, beta_url=url)
                result = self.stamp(root, plist)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(plistlib.loads(plist.read_bytes())["FusionUpdateFeedURL"], PLACEHOLDER)

    def test_missing_beta_or_invalid_owner_fails_before_stamping(self):
        for contract_change in ("missing-beta", "invalid-owner"):
            with self.subTest(change=contract_change), tempfile.TemporaryDirectory(dir=SCRATCH) as temporary:
                root = Path(temporary)
                plist = self.fixture(root)
                contract_path = root / "Support/Packaging.conf"
                contract = contract_path.read_text()
                if contract_change == "missing-beta":
                    contract = "\n".join(line for line in contract.splitlines()
                                         if not line.startswith("FUSION_BETA_UPDATE_FEED_URL=")) + "\n"
                else:
                    contract += '\nFUSION_GITHUB_OWNER="bad/owner"\n'
                contract_path.write_text(contract)
                self.assertNotEqual(self.stamp(root, plist).returncode, 0)
                self.assertEqual(plistlib.loads(plist.read_bytes())["FusionUpdateFeedURL"], PLACEHOLDER)

    def test_stale_developer_input_is_rejected_in_both_flavors(self):
        for profile in ("private", "public"):
            with self.subTest(profile=profile), tempfile.TemporaryDirectory(dir=SCRATCH) as temporary:
                root = Path(temporary)
                plist = self.fixture(root)
                result = self.stamp(root, plist, profile=profile,
                                    developer="https://dev.example.invalid/feed.json")
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(plistlib.loads(plist.read_bytes())["FusionUpdateFeedURL"], PLACEHOLDER)

    def test_preexisting_build_keys_are_rejected(self):
        for key, value in (("FusionDeveloperUpdateFeedURL", "https://dev.example.invalid/feed.json"),
                           ("FusionUpdateGitHubOwner", OWNER)):
            with self.subTest(key=key), tempfile.TemporaryDirectory(dir=SCRATCH) as temporary:
                root = Path(temporary)
                plist = self.fixture(root)
                info = plistlib.loads(plist.read_bytes())
                info[key] = value
                plist.write_bytes(plistlib.dumps(info))
                self.assertNotEqual(self.stamp(root, plist).returncode, 0)

    def test_verification_requires_exact_stamped_keys_without_build_inputs(self):
        for profile in ("private", "public"):
            for key, value in (("FusionUpdateFeedURL", "https://github.com/other/fusion/releases/latest/download/fusion-macos-update.json"),
                               ("FusionBetaUpdateFeedURL", "https://github.com/other/fusion/releases/download/macos-beta-latest/fusion-macos-update.json"),
                               ("FusionUpdateGitHubOwner", "other"),
                               ("FusionDeveloperUpdateFeedURL", "https://dev.example.invalid/feed.json")):
                with self.subTest(profile=profile, key=key), tempfile.TemporaryDirectory(dir=SCRATCH) as temporary:
                    root = Path(temporary)
                    plist = self.fixture(root)
                    self.assertEqual(self.stamp(root, plist, profile=profile).returncode, 0)
                    info = plistlib.loads(plist.read_bytes())
                    info[key] = value
                    plist.write_bytes(plistlib.dumps(info))
                    result = self.run_shell(root, 'verify_packaged_update_feed_plist "$2"', plist,
                                            profile=profile)
                    self.assertNotEqual(result.returncode, 0)

    def make_manifest(self, root, profile, *extra, embedded="stable"):
        """Runs the script on a synthetic app and returns its result and the manifest's bytes, if any."""
        plist = self.fixture(root)
        bundle_plist = root / "Fusion.app/Contents/Info.plist"
        bundle_plist.parent.mkdir(parents=True)
        shutil.copy2(plist, bundle_plist)
        self.assertEqual(self.stamp(root, bundle_plist, profile=profile).returncode, 0)
        if embedded is not None:
            result = self.run_shell(root, 'stamp_build_track_plist "$2" "$3"', bundle_plist, embedded, profile=profile)
            self.assertEqual(result.returncode, 0, result.stderr)
        dmg = root / f"Fusion-{VERSION}.dmg"
        dmg.write_bytes(b"synthetic-dmg")
        before = bundle_plist.read_bytes()
        env = {key: value for key, value in os.environ.items() if key != DEV_INPUT}
        env["FUSION_RELEASE_PROFILE"] = profile
        result = subprocess.run(["/bin/bash", str(root / "script/create_update_manifest.sh"),
                                 "--app", str(bundle_plist.parent.parent), "--dmg", str(dmg),
                                 "--release-notes", "Synthetic release", *extra],
                                capture_output=True, text=True, env=env)
        self.assertEqual((bundle_plist.read_bytes(), dmg.read_bytes()), (before, b"synthetic-dmg"))
        manifest = root / "fusion-macos-update.json"
        return result, manifest.read_bytes() if manifest.exists() else None

    def test_manifest_points_at_the_release_of_its_track(self):
        # The bytes are spelled out, so the Stable manifest cannot change by accident.
        digest = "bf55618abcf4f76365c1784a970a08f5c650c6fc3ad8a613a042601c9a688b61"
        for profile in ("private", "public"):
            for extra, tag in (((), "fusion"), (("--track", "stable"), "fusion"), (("--track", "beta"), "fusion-beta")):
                with self.subTest(profile=profile, extra=extra), tempfile.TemporaryDirectory(dir=SCRATCH) as temporary:
                    result, manifest = self.make_manifest(Path(temporary), profile, *extra,
                                                          embedded="beta" if tag == "fusion-beta" else "stable")
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertEqual(manifest.decode(),
                                     f'{{"version":"{VERSION}","build":{BUILD},'
                                     f'"dmg_url":"https://github.com/{OWNER}/fusion/releases/download/{tag}-{VERSION}-{BUILD}/Fusion-{VERSION}.dmg",'
                                     f'"dmg_sha256":"{digest}","dmg_size":13,"minimum_macos":"14.0",'
                                     '"release_notes":"Synthetic release"}\n')

    def test_manifest_requires_the_embedded_build_track(self):
        for embedded, extra in ((None, ()), ("beta", ()), ("stable", ("--track", "beta")),
                                ("beta", ("--track", "stable"))):
            with self.subTest(embedded=embedded, extra=extra), tempfile.TemporaryDirectory(dir=SCRATCH) as temporary:
                result, manifest = self.make_manifest(Path(temporary), "private", *extra, embedded=embedded)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("embedded build track must match", result.stderr)
                self.assertIsNone(manifest)

    def test_manifest_refuses_another_track(self):
        for extra in (("--track", "developer"), ("--track", "Beta"), ("--track", ""), ("--track",),
                      ("--channel", "beta"), ("--track", "beta", "more")):
            with self.subTest(extra=extra), tempfile.TemporaryDirectory(dir=SCRATCH) as temporary:
                result, manifest = self.make_manifest(Path(temporary), "public", *extra)
                self.assertEqual(result.returncode, 64)
                self.assertIsNone(manifest)

    def test_materialized_updater_resources_exclude_feed_inputs(self):
        self.assertNotIn("FUSION_DEVELOPER_UPDATE_PROFILE",
                         (APP / "script/build_candidate.sh").read_text())
        for profile in ("private", "public"):
            with self.subTest(profile=profile), tempfile.TemporaryDirectory(dir=SCRATCH) as temporary:
                root = Path(temporary)
                self.fixture(root)
                updater = root / "Updater"
                (updater / "Support").mkdir(parents=True)
                (updater / "script").mkdir()
                result = self.run_shell(root, 'stage_updater_packaging_contract "$2"',
                                        updater / "Support/Packaging.conf", profile=profile)
                self.assertEqual(result.returncode, 0, result.stderr)
                contract = (updater / "Support/Packaging.conf").read_bytes()
                for marker in (b"FUSION_UPDATE_FEED_URL", b"FUSION_BETA_UPDATE_FEED_URL",
                               b"FUSION_DEVELOPER_UPDATE_FEED_URL"):
                    self.assertNotIn(marker, contract)
                for name in ("update_candidate.sh", "install_candidate.sh", "packaging_common.sh"):
                    shutil.copy2(APP / "script" / name, updater / "script" / name)
                self.assertFalse((updater / "script/packaging_update_feeds.sh").exists())
                payload = b"".join(path.read_bytes() for path in updater.rglob("*") if path.is_file())
                for marker in (b"FUSION_DEVELOPER_UPDATE_FEED_URL", b"FusionDeveloperUpdateFeedURL",
                               b"FUSION_DEVELOPER_UPDATE_PROFILE", b"example-nas-scale"):
                    self.assertNotIn(marker, payload)


if __name__ == "__main__":
    unittest.main()
