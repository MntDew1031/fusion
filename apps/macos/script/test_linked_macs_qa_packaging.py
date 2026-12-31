#!/usr/bin/env python3
"""Exercise the QA builder's arguments and plist writer without signing or launching."""
import plistlib
from pathlib import Path
import subprocess
import tempfile
import unittest

APP = Path(__file__).resolve().parent.parent
BUILDER = APP / "script/build_qa_profile.sh"
NETWORK_PROMPT = ("Fusion uses your local network to find and pair with another Mac when you turn on Linked Macs, "
                  "and to connect to self-hosted AI model servers you configure.")


class LinkedMacsQAPackagingTests(unittest.TestCase):
    def emit(self, *arguments):
        source = BUILDER.read_text()
        cli = source[source.index("usage() {"):source.index("# Match the production custom-provider endpoint")]
        start = source.index('info_plist="$bundle/Contents/Info.plist"')
        end = source.index('if [[ -n "$chat_sync_manifest" ]]; then', start)
        with tempfile.TemporaryDirectory(prefix="linked-macs-qa-plist-") as scratch:
            bundle = Path(scratch) / "Fusion Chat QA.app"
            (bundle / "Contents").mkdir(parents=True)
            prologue = '''set -euo pipefail
umask 077
app_root="$1"
bundle="$2"
shift 2
source "$app_root/script/packaging_common.sh"
freeze_packaging_contract
bundle_id=com.example.fusion.linked-macs-test
'''
            result = subprocess.run(
                ["/bin/bash", "-c", prologue + cli + source[start:end], "qa-plist", str(APP), str(bundle),
                 "--endpoint", "http://127.0.0.1:1/v1", *arguments], capture_output=True, text=True)
            plist = bundle / "Contents/Info.plist"
            return result, plistlib.loads(plist.read_bytes()) if plist.exists() else {}

    def test_opted_in_qa_profile_declares_both_nearby_services_and_explains_pairing(self):
        result, info = self.emit("--linked-macs")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(info["NSBonjourServices"], ["_fusion-pair._tcp", "_fusion-peer._tcp"])
        self.assertEqual(info["NSLocalNetworkUsageDescription"], NETWORK_PROMPT)
        self.assertEqual(info["CFBundleIdentifier"], "com.example.fusion.linked-macs-test")

    def test_ordinary_qa_and_release_plists_keep_the_model_only_network_description(self):
        result, ordinary = self.emit()
        self.assertEqual(result.returncode, 0, result.stderr)
        release = plistlib.loads((APP / "Support/Info.plist").read_bytes())
        for info in (ordinary, release):
            self.assertNotIn("NSBonjourServices", info)
            self.assertEqual(info["NSLocalNetworkUsageDescription"],
                             "Fusion connects to self-hosted AI model servers that you configure on your local network.")

    def test_linked_macs_rejects_another_qa_entry_point_before_writing_the_plist(self):
        result, info = self.emit("--linked-macs", "--device-link", "--hardened-runtime")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Linked Macs QA requires the ordinary QA entry point", result.stderr)
        self.assertEqual(info, {})


if __name__ == "__main__":
    unittest.main(verbosity=2)
