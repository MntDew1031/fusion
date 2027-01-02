#!/usr/bin/env python3
"""Check track selection and metadata with disposable files, without a Swift build."""
from pathlib import Path
import plistlib
import hashlib
import shutil
import subprocess
import tempfile
import unittest

import verify_release_build as release

SCRIPT = Path(__file__).resolve().parent
PLIST = SCRIPT.parent / "Support/Info.plist"
COMMON = SCRIPT / "packaging_common.sh"
MODEL_REASON = "Fusion connects to self-hosted AI model servers that you configure on your local network."
BETA_REASON = ("Fusion connects to self-hosted AI model servers that you configure on your local network. "
               "When you turn on Linked Macs, Fusion also finds and pairs with another Mac on your home network.")


class ReleaseTrackTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name).resolve()
        self.plist = self.root / "Info.plist"
        shutil.copy2(PLIST, self.plist)

    def shell(self, command, track="stable", common=COMMON, success=True):
        result = subprocess.run(["/bin/bash", "-c", 'set -euo pipefail; source "$1"; ' + command,
                                 "track-test", str(common), str(self.plist), track],
                                capture_output=True, text=True)
        self.assertEqual(result.returncode == 0, success, result.stdout + result.stderr)

    def test_only_explicit_beta_adds_the_condition_to_the_release_build(self):
        source = (SCRIPT / "build_candidate.sh").read_text()
        parse = source[source.index("track=stable"):source.index("export FUSION_RELEASE_PROFILE")]
        build_flags = source[source.index("swift_build=("):source.index('"${swift_build[@]}"')]
        script = ('set -euo pipefail\napp_root=fixture\nswift_scratch=fixture\nrepository_root=fixture\n'
                  + parse + build_flags + 'printf "%s\\n" "$track" "${swift_build[@]}"')
        for args, track in [((), "stable"), (("--track", "stable"), "stable"), (("--track", "beta"), "beta"),
                            (("--track", "Beta"), None), (("--track",), None), (("--track", "beta", "x"), None)]:
            with self.subTest(args=args):
                result = subprocess.run(["/bin/bash", "-c", script, "track-test", *args], text=True, capture_output=True)
                self.assertEqual(result.returncode, 0 if track else 64, result.stderr)
                if track:
                    flags = result.stdout.splitlines()
                    self.assertEqual(flags[0], track)
                    self.assertEqual(flags.count("-DFUSION_RELEASE_BUILD"), 1)
                    self.assertEqual(flags.count("-DFUSION_LINKED_MACS_BETA"), int(track == "beta"))

    def test_read_only_checks_accept_both_packages_and_the_original_unstamped_plist(self):
        updater = self.root / "Updater"
        (updater / "script").mkdir(parents=True)
        (updater / "Support").mkdir()
        common = updater / "script/packaging_common.sh"
        shutil.copy2(COMMON, common)
        self.shell('stage_updater_packaging_contract "$(dirname "$2")/Updater/Support/Packaging.conf"')
        payload = b"".join(path.read_bytes() for path in updater.rglob("*") if path.is_file())
        for marker in (b"Linked Macs", b"_fusion-pair._tcp", b"_fusion-peer._tcp"):
            self.assertNotIn(marker, payload)
        model = plistlib.loads(PLIST.read_bytes())["NSLocalNetworkUsageDescription"]
        self.assertEqual(model, MODEL_REASON)
        for track in (None, "stable", "beta"):
            with self.subTest(track=track):
                shutil.copy2(PLIST, self.plist)
                if track:
                    self.shell('stamp_build_track_plist "$2" "$3"; verify_build_track_plist "$2" "$3"', track)
                    self.shell('stamp_build_track_plist "$2" "$3"', track, success=False)
                self.shell('verify_packaging_plist "$2"')
                self.shell('verify_packaging_plist "$2"', common=common)
                info = plistlib.loads(self.plist.read_bytes())
                self.assertEqual(info.get("FusionBuildTrack"), track)
                if track == "beta":
                    self.assertEqual(info["NSBonjourServices"], ["_fusion-pair._tcp", "_fusion-peer._tcp"])
                    self.assertEqual(info["NSLocalNetworkUsageDescription"], model)
                    info["NSBonjourServices"].reverse()
                else:
                    self.assertNotIn("NSBonjourServices", info)
                    self.assertEqual(info["NSLocalNetworkUsageDescription"], model)
                    info["NSBonjourServices"] = []
                self.plist.write_bytes(plistlib.dumps(info))
                self.shell('verify_package_network "$2"', common=common, success=False)
                self.shell('verify_package_network "$2"', success=False)

    def test_beta_rejects_missing_wrong_or_surplus_declarations_and_bad_tracks(self):
        self.shell('stamp_build_track_plist "$2" beta')
        original = plistlib.loads(self.plist.read_bytes())
        for key, value in (("FusionBuildTrack", "Beta"), ("FusionBuildTrack", False),
                           ("NSBonjourServices", None), ("NSBonjourServices", original["NSBonjourServices"] + ["extra"]),
                           ("NSLocalNetworkUsageDescription", BETA_REASON)):
            with self.subTest(key=key, value=value):
                info = original.copy()
                if value is None:
                    del info[key]
                else:
                    info[key] = value
                self.plist.write_bytes(plistlib.dumps(info))
                self.shell('verify_build_track_plist "$2" beta', success=False)
                self.shell('verify_package_network "$2"', success=False)

    def test_localized_beta_reason_is_installed_in_app_and_stable_has_no_override(self):
        bundle = self.root / "Fusion.app"
        (bundle / "Contents/Resources").mkdir(parents=True)
        localized = bundle / "Contents/Resources/en.lproj/InfoPlist.strings"
        release.check_localized_network_purpose(bundle, "beta", stamp=True)
        self.assertTrue(localized.is_file())
        self.assertEqual(plistlib.loads(localized.read_bytes()),
                         {"NSLocalNetworkUsageDescription": BETA_REASON})
        subprocess.run(["/usr/bin/plutil", "-lint", str(localized)], check=True, capture_output=True)
        release.check_localized_network_purpose(bundle, "beta")
        for bad in ({}, {"NSLocalNetworkUsageDescription": release.MODEL_PURPOSE},
                    {"NSLocalNetworkUsageDescription": release.BETA_PURPOSE, "extra": "value"}):
            localized.write_bytes(plistlib.dumps(bad))
            with self.assertRaises(ValueError):
                release.check_localized_network_purpose(bundle, "beta")
        localized.unlink()
        with self.assertRaises(ValueError):
            release.check_localized_network_purpose(bundle, "beta")
        target = self.root / "outside.strings"
        target.write_bytes(plistlib.dumps({"NSLocalNetworkUsageDescription": release.BETA_PURPOSE}))
        localized.symlink_to(target)
        with self.assertRaises(ValueError):
            release.check_localized_network_purpose(bundle, "beta")
        localized.unlink()
        release.check_localized_network_purpose(bundle, "stable", stamp=True)
        release.check_localized_network_purpose(bundle, "stable")
        localized.write_bytes(plistlib.dumps({"NSLocalNetworkUsageDescription": release.BETA_PURPOSE}))
        with self.assertRaises(ValueError):
            release.check_localized_network_purpose(bundle, "stable")

    def test_candidate_stamp_and_release_verification_cli_cover_localized_resource(self):
        bundle = self.root / "Fusion.app"
        (bundle / "Contents/Resources").mkdir(parents=True)
        plist = bundle / "Contents/Info.plist"
        shutil.copy2(PLIST, plist)
        executable = self.root / "executable"
        executable.write_bytes(b"\x00".join(release.BETA_MARKERS))
        cli = ["/usr/bin/python3", "-B", str(SCRIPT / "verify_release_build.py"), "--track", "beta"]
        subprocess.run(cli + ["--stamp", "--plist", str(plist)], check=True)
        subprocess.run(cli + ["--bundle", str(bundle), "--stamp-localization"], check=True)
        verify = cli + ["--bundle", str(bundle), "--plist", str(plist), "--executable", str(executable)]
        subprocess.run(verify, check=True)
        (bundle / "Contents/Resources/en.lproj/InfoPlist.strings").unlink()
        self.assertNotEqual(subprocess.run(verify, capture_output=True).returncode, 0)

    def test_updater_digest_matches_raw_beta_metadata(self):
        self.shell('stamp_build_track_plist "$2" beta')
        info = plistlib.loads(self.plist.read_bytes())
        material = "\n".join([info["NSLocalNetworkUsageDescription"], *info["NSBonjourServices"], ""])
        expected = hashlib.sha256(material.encode()).hexdigest()
        digest = subprocess.check_output(["/usr/bin/python3", "-B", str(SCRIPT / "verify_release_build.py"),
                                          "--updater-network-digest"], text=True).strip()
        self.assertEqual(expected, "171516140b032234f715ec13c511568e0b21d2e987884626bb369dc7c0f66417")
        self.assertEqual(digest, expected)

    def test_executable_marker_checks_reject_missing_and_cross_track_code_and_proof_launchers(self):
        binary = self.root / "markers"
        binary.write_bytes(b"unrelated app code")
        release.check_executable(binary, "stable")
        with self.assertRaises(ValueError):
            release.check_executable(binary, "beta")
        beta = b"\x00".join(release.BETA_MARKERS)
        binary.write_bytes(beta)
        release.check_executable(binary, "beta")
        with self.assertRaises(ValueError):
            release.check_executable(binary, "stable")
        for marker in (b"--mac-peer-loopback-proof", b"joined-mac-fixture@example.test"):
            binary.write_bytes(beta + marker)
            with self.assertRaises(ValueError):
                release.check_executable(binary, "beta")


if __name__ == "__main__":
    unittest.main()
