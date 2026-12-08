#!/usr/bin/env python3
"""Focused regression tests for the isolated SwiftPM suite output parser."""

from __future__ import annotations

import contextlib
import importlib.util
import io
import json
from pathlib import Path
import re
import tempfile
import unittest
from unittest.mock import patch


SPEC = importlib.util.spec_from_file_location(
    "macos_isolated", Path(__file__).with_name("test-macos-isolated.py")
)
assert SPEC is not None and SPEC.loader is not None
HARNESS = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(HARNESS)


class XCTestRecordParserTests(unittest.TestCase):
    def test_terminal_record_after_unterminated_test_output(self) -> None:
        output = (
            "Test Case '-[FusionMacTests.SampleTests testExample]' started.\n"
            "unfinished telemetry Test Case '-[FusionMacTests.SampleTests testExample]' "
            "passed (2.138 seconds).\n"
        )
        records, errors = HARNESS.parse_xctest_records([("stdout", output.encode())])
        self.assertEqual(records, {
            "FusionMacTests.SampleTests/testExample": ["started", "passed"]
        })
        self.assertEqual(errors, [])

    def test_prefixed_start_is_not_accepted(self) -> None:
        output = "user output Test Case '-[FusionMacTests.SampleTests testExample]' started.\n"
        records, errors = HARNESS.parse_xctest_records([("stdout", output.encode())])
        self.assertEqual(records, {})
        self.assertEqual(errors, [])


class ChatSyncScaleIsolationTests(unittest.TestCase):
    def test_scale_test_is_alone_and_sibling_only_matches_remaining_filter(self) -> None:
        scale = "FusionMacTests.NativeChatSyncScaleTests/testDocumentedLimitsAndSnapshotAtFullEnvelopeThenFeed"
        sibling = "FusionMacTests.NativeChatSyncScaleTests/testTranscriptPagesPreserveUTF8AtMultibyteBoundary"
        fixed = "FusionMacTests.SourceSaveFixtureTests/testFixed"
        ordinary = "FusionMacTests.SampleTests/testOrdinary"
        groups = HARNESS.partition_inventory([scale, sibling, fixed, ordinary])
        self.assertEqual(groups.get("chat-sync-scale"), [scale])
        self.assertEqual(groups["remaining"], [sibling, ordinary])
        scale_pattern, _ = HARNESS.anchored_class_filter(groups["chat-sync-scale"])
        ordinary_pattern, _ = HARNESS.anchored_class_filter(groups["remaining"])
        self.assertTrue(re.fullmatch(scale_pattern, scale))
        self.assertFalse(re.fullmatch(scale_pattern, sibling))
        self.assertTrue(re.fullmatch(ordinary_pattern, sibling))
        self.assertFalse(re.fullmatch(ordinary_pattern, scale))


class PlannedSkipExitTests(unittest.TestCase):
    def test_complete_skipped_suite_normalizes_swiftpm_exit_one(self) -> None:
        self.assertTrue(self.fixture("skipped", ""))
        self.assertFalse(self.fixture("failed", ""))
        self.assertFalse(self.fixture("skipped", "error: test process exited unexpectedly"))

    def fixture(self, outcome: str, stderr: str) -> bool:
        def run(_command, stdout, stderr_file):
            suite = "passed" if outcome == "skipped" else "failed"
            failures = 0 if outcome == "skipped" else 1
            skipped = ", with 1 test skipped and" if outcome == "skipped" else ", with"
            stdout.write_text(
                "Test Suite 'Selected tests' started at 2026-11-14 00:00:00.000.\n"
                "Test Case '-[FusionMacTests.SampleTests testExample]' started.\n"
                f"Test Case '-[FusionMacTests.SampleTests testExample]' {outcome} (0.001 seconds).\n"
                f"Test Suite 'Selected tests' {suite} at 2026-11-14 00:00:00.001.\n"
                f"Executed 1 test{skipped} {failures} failures (0 unexpected) in 0.001 (0.001) seconds\n"
            )
            stderr_file.write_text(stderr)
            return {"returnCode": 1, "launchError": None}

        with tempfile.TemporaryDirectory() as root, patch.object(HARNESS, "run_command", run):
            result = HARNESS.run_group("remaining", ["FusionMacTests.SampleTests/testExample"], Path(root), "native")
            return result["success"]


class BuildSystemForwardingTests(unittest.TestCase):
    def run_fixture(self, engine: str | None) -> tuple[list[list[str]], dict]:
        inventory = (
            "FusionMacTests.SourceSaveFixtureTests/testFixed\n"
            "FusionMacTests.OtherFixtureTests/testOther\n"
            f"{HARNESS.CHAT_SYNC_SCALE_CASE}\n"
        )
        commands: list[list[str]] = []

        def fake_run(command: list[str], stdout: Path, stderr: Path) -> dict:
            commands.append(command)
            if command[-1] == "list":
                stdout.write_text(inventory, encoding="utf-8")
            else:
                matching = [test_id for test_id in inventory.splitlines() if re.fullmatch(command[-1], test_id)]
                self.assertEqual(len(matching), 1)
                test_class, test_method = matching[0].split("/")
                stdout.write_text(
                    f"Test Case '-[{test_class} {test_method}]' started.\n"
                    f"Test Case '-[{test_class} {test_method}]' passed (0.001 seconds).\n",
                    encoding="utf-8",
                )
            stderr.write_bytes(b"")
            return {"command": command, "returnCode": 0, "launchError": None}

        with tempfile.TemporaryDirectory() as root, patch.object(HARNESS, "run_command", fake_run):
            output = Path(root) / "result"
            argv = ["--output-dir", str(output)]
            if engine is not None:
                argv += ["--build-system", engine]
            with contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(HARNESS.main(argv), 0)
            return commands, json.loads((output / "report.json").read_text(encoding="utf-8"))

    def test_native_engine_reaches_fresh_inventory_and_all_exhaustive_groups(self) -> None:
        commands, report = self.run_fixture("native")
        self.assertEqual(len(commands), 4)
        for command in commands:
            self.assertEqual(command[command.index("--build-system") + 1], "native")
        self.assertEqual(commands[0][-1], "list")
        self.assertTrue(all(command[command.index("--skip-build") + 1:command.index("--filter")]
                            == ["--jobs", "1"] for command in commands[1:]))
        self.assertIn("SourceSaveFixtureTests", commands[1][-1])
        self.assertEqual(commands[2][-1], "^(?:" + re.escape(HARNESS.CHAT_SYNC_SCALE_CASE) + ")$")
        self.assertIn("OtherFixtureTests", commands[3][-1])
        self.assertEqual(report["buildSystem"], "native")
        self.assertTrue(report["partition"]["disjoint"])
        self.assertTrue(report["partition"]["unionEqualsInventory"])
        self.assertTrue(report["success"])
        self.assertEqual(sum(group["reconciliation"]["coveredExpectedCount"]
                             for group in report["groups"].values()), 3)

    def test_omission_preserves_toolchain_default(self) -> None:
        commands, report = self.run_fixture(None)
        self.assertTrue(all("--build-system" not in command for command in commands))
        self.assertEqual(report["buildSystem"], "toolchain-default")
        self.assertTrue(report["success"])

    def test_swiftbuild_engine_is_forwarded(self) -> None:
        commands, report = self.run_fixture("swiftbuild")
        self.assertTrue(all(command[command.index("--build-system") + 1] == "swiftbuild"
                            for command in commands))
        self.assertEqual(report["buildSystem"], "swiftbuild")
        self.assertTrue(report["success"])

    def test_zero_exit_with_unfinished_case_is_explicit_in_summary(self) -> None:
        def fake_run(command: list[str], stdout: Path, stderr: Path) -> dict:
            fixed = "FusionMacTests.SourceSaveFixtureTests/testFixed"
            scale = HARNESS.CHAT_SYNC_SCALE_CASE
            remaining = "FusionMacTests.OtherFixtureTests/"
            if command[-1] == "list":
                result = f"{fixed}\n{scale}\n{remaining}testStarted\n{remaining}testMissing\n"
            elif "SourceSaveFixtureTests" in command[-1]:
                result = ("Test Case '-[FusionMacTests.SourceSaveFixtureTests testFixed]' started.\n"
                          "Test Case '-[FusionMacTests.SourceSaveFixtureTests testFixed]' passed (0.001 seconds).\n")
            elif re.fullmatch(command[-1], scale):
                cls, method = scale.split("/")
                result = f"Test Case '-[{cls} {method}]' started.\nTest Case '-[{cls} {method}]' passed (0.001 seconds).\n"
            else:
                result = "Test Case '-[FusionMacTests.OtherFixtureTests testStarted]' started.\n"
            stdout.write_text(result, encoding="utf-8")
            stderr.write_bytes(b"")
            return {"returnCode": 0, "launchError": None}

        with tempfile.TemporaryDirectory() as root, patch.object(HARNESS, "run_command", fake_run):
            output = io.StringIO()
            with contextlib.redirect_stdout(output):
                self.assertEqual(HARNESS.main(["--output-dir", str(Path(root) / "result")]), 1)
            summary = json.loads(output.getvalue())
        self.assertFalse(summary["success"])
        self.assertIn("exit 0", summary["failures"][0])
        self.assertIn("2 missing", summary["failures"][0])
        self.assertIn("1 unbalanced", summary["failures"][0])
        self.assertIn("FusionMacTests.OtherFixtureTests/testStarted", summary["failures"][0])

    def test_unknown_engine_is_rejected_before_launch(self) -> None:
        with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as caught:
            HARNESS.parse_args(["--output-dir", "unused", "--build-system", "unknown"])
        self.assertEqual(caught.exception.code, 2)


class PackagingEngineSelectionTests(unittest.TestCase):
    def test_build_and_bin_lookup_use_native_in_each_packaging_entry(self) -> None:
        scripts = Path(__file__).resolve().parent.parent / "apps/macos/script"
        # Recovery packaging uses build_candidate.sh since fbeeeb9d.
        self.assertFalse((scripts / "build_recovery_candidate.sh").exists())
        for name in ("build_candidate.sh", "build_and_run.sh", "build_qa_profile.sh",
                     "build_project_fixture.sh"):
            with self.subTest(script=name):
                source = (scripts / name).read_text(encoding="utf-8")
                build_lines = [line for line in source.splitlines() if "swift build " in line]
                self.assertEqual(len(build_lines), 2)
                self.assertTrue(all("--build-system native" in line for line in build_lines))
                self.assertEqual(source.count("--show-bin-path"), 1)


if __name__ == "__main__":
    unittest.main()
