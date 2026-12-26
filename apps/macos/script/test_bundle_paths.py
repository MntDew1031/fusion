#!/usr/bin/env python3
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


GATE = Path(__file__).with_name("check_bundle_paths.py")


class BundlePathTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="fusion-path-gate-")
        self.addCleanup(self.temporary.cleanup)
        self.bundle = Path(self.temporary.name) / "Fusion.app"
        self.bundle.mkdir()

    def scan(self, *options):
        process = subprocess.run([sys.executable, GATE, self.bundle, *options], capture_output=True, text=True)
        self.assertEqual(process.stderr, "")
        counts = dict(entry.split("=") for entry in process.stdout.split())
        return process.returncode, {key: int(value) for key, value in counts.items()}

    def test_relative_module_names_pass(self):
        (self.bundle / "runtime.cjs").write_text('"node_modules/synthetic/index.js"')
        status, counts = self.scan()
        self.assertEqual(status, 0)
        self.assertEqual(counts["files"], 1)
        self.assertEqual(counts["affected_entries"], 0)

    def test_synthetic_home_paths_fail_in_text_and_mach_o(self):
        (self.bundle / "runtime.cjs").write_text("require('/Users/example/project/module')")
        (self.bundle / "executable").write_bytes(b"\xcf\xfa\xed\xfe\x00/home/example/source.swift\x00")
        status, counts = self.scan()
        self.assertEqual(status, 1)
        self.assertEqual(counts["mach_o"], 1)
        self.assertEqual(counts["home_paths"], 2)
        self.assertEqual(counts["affected_entries"], 2)

    def test_external_volume_paths_fail_in_text_and_mach_o(self):
        (self.bundle / "runtime.cjs").write_text('"/Volumes/Example Work/source.js"')
        (self.bundle / "executable").write_bytes(
            b"\xcf\xfa\xed\xfe\x00/Volumes/fixture/build/Bundle.bundle\x00"
        )
        status, counts = self.scan()
        self.assertEqual(status, 1)
        self.assertEqual(counts["volume_paths"], 2)
        self.assertEqual(counts["affected_entries"], 2)

    def test_system_volume_firmlink_passes(self):
        (self.bundle / "sandbox").write_text('"/System/Volumes/Data/private/var"')
        status, counts = self.scan()
        self.assertEqual(status, 0)
        self.assertEqual(counts["volume_paths"], 0)

    def test_unsigned_mode_rejects_home_paths_in_unpinned_node(self):
        destination = self.bundle / "Contents" / "Resources" / "Updater"
        destination.mkdir(parents=True)
        (destination / "fusion-node").write_bytes(b"fixture /Users/example/build")
        status, counts = self.scan("--unsigned-mac-app")
        self.assertEqual(status, 1)
        self.assertEqual(counts["home_paths"], 1)
        self.assertEqual(counts["official_node_home_paths"], 0)

    def test_build_and_vault_names_fail(self):
        from check_bundle_paths import BUILD_DIRECTORY
        for value in (b"fusion-build-worktrees", b"Obsidian%20Vault", b"AI Memory", b"claude_mem", b"ai_mem"):
            self.assertIsNotNone(BUILD_DIRECTORY.search(value))
        (self.bundle / "runtime.cjs").write_bytes(b"relative/fusion-build-worktrees/module.js")
        status, counts = self.scan()
        self.assertEqual(status, 1)
        self.assertEqual(counts["build_directories"], 1)

    def test_build_root_and_symlink_are_checked_without_following(self):
        build = Path(self.temporary.name) / "source"
        (self.bundle / "path").write_text(str(build / "module"))
        outside = Path(self.temporary.name) / "outside"
        outside.mkdir()
        (outside / "unshipped").write_text("/Users/example/document")
        os.symlink(outside, self.bundle / "directory-link")
        os.symlink("/home/example/document", self.bundle / "path-link")
        status, counts = self.scan("--build-root", build)
        self.assertEqual(status, 1)
        self.assertEqual(counts["files"], 1)
        self.assertEqual(counts["links"], 2)
        self.assertEqual(counts["build_root_paths"], 1)
        self.assertEqual(counts["home_paths"], 1)

    def test_forbidden_entry_name_fails_even_when_empty(self):
        (self.bundle / "fusion-build-worktrees").mkdir()
        status, counts = self.scan()
        self.assertEqual(status, 1)
        self.assertEqual(counts["directories"], 1)
        self.assertEqual(counts["affected_entries"], 1)

    def test_unscannable_special_entry_fails(self):
        os.mkfifo(self.bundle / "fixture-pipe")
        status, counts = self.scan()
        self.assertEqual(status, 1)
        self.assertEqual(counts["errors"], 1)


if __name__ == "__main__":
    unittest.main()
