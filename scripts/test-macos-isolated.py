#!/usr/bin/env python3
"""Run the complete macOS Swift test inventory in isolated processes.

Fixed-descriptor fixtures need a separate process. The large chat-sync
scale case also needs a fresh process for its peak RSS assertion. The harness
derives all partitions from one SwiftPM inventory and runs them sequentially
against the same existing build.

Supplying ``--inventory`` skips ``swift test ... list``.  The caller is
responsible for proving that the supplied inventory describes the unchanged
build; this script records the input but does not claim that freshness.

Terminating only the harness PID does not own or drain descendant native test
processes.  Before another run, the caller must retain and verify that those
processes have settled.
"""

from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys
import time
from typing import Any, Iterable


SCHEMA_VERSION = 1
REPOSITORY_ROOT = Path(__file__).resolve().parent.parent
PACKAGE_PATH = "apps/macos"
GROUPS = ("fixed-descriptor", "chat-sync-scale", "remaining")
CHAT_SYNC_SCALE_CASE = "FusionMacTests.NativeChatSyncScaleTests/testDocumentedLimitsAndSnapshotAtFullEnvelopeThenFeed"
INVENTORY_LINE = re.compile(
    r"^(?P<class>[A-Za-z_][A-Za-z0-9_]*(?:\.[^/\s]+)+)/(?P<method>[^/\s]+)$"
)
XCTEST_CASE = re.compile(
    r"^Test Case '-\[(?P<class>[^\s\]]+) (?P<method>[^\]\s]+)\]' "
    r"(?P<status>started|passed|failed|skipped)"
    r"(?P<suffix>\.| \([0-9]+(?:\.[0-9]+)? seconds\)\.)$"
)


def utc_now() -> str:
    return dt.datetime.now(dt.timezone.utc).isoformat()


def sha256_bytes(value: bytes) -> str:
    return hashlib.sha256(value).hexdigest()


def write_json(path: Path, value: Any) -> None:
    path.write_text(json.dumps(value, indent=2, sort_keys=True) + "\n", encoding="utf-8")


def parse_inventory(raw: bytes) -> tuple[list[str], list[str], list[dict[str, Any]]]:
    names: list[str] = []
    counts: dict[str, int] = {}
    errors: list[dict[str, Any]] = []
    try:
        decoded = raw.decode("utf-8", errors="strict")
    except UnicodeDecodeError as error:
        return [], [], [{
            "byteEnd": error.end,
            "byteStart": error.start,
            "reason": "invalid UTF-8",
        }]
    for line_number, line in enumerate(decoded.splitlines(), start=1):
        if not line.strip():
            continue
        if not INVENTORY_LINE.fullmatch(line):
            errors.append({
                "line": line,
                "lineNumber": line_number,
                "reason": "unrecognized nonempty inventory line",
            })
            continue
        names.append(line)
        counts[line] = counts.get(line, 0) + 1
    duplicates = sorted(name for name, count in counts.items() if count > 1)
    return names, duplicates, errors


def class_name(test_id: str) -> str:
    return test_id.split("/", 1)[0]


def class_leaf(qualified_class: str) -> str:
    return qualified_class.rsplit(".", 1)[-1]


def is_fixed_descriptor_class(qualified_class: str) -> bool:
    leaf = class_leaf(qualified_class)
    return leaf.startswith("SourceSave") or leaf == "ProjectFileWriteWorkerTests"


def partition_inventory(inventory: Iterable[str]) -> dict[str, list[str]]:
    result = {name: [] for name in GROUPS}
    for test_id in inventory:
        if test_id == CHAT_SYNC_SCALE_CASE:
            group = "chat-sync-scale"
        else:
            group = "fixed-descriptor" if is_fixed_descriptor_class(class_name(test_id)) else "remaining"
        result[group].append(test_id)
    return result


def anchored_class_filter(test_ids: Iterable[str]) -> tuple[str, list[str]]:
    selected = list(test_ids)
    classes = sorted({class_name(test_id) for test_id in selected})
    scale_class = class_name(CHAT_SYNC_SCALE_CASE)
    whole = [re.escape(value) for value in classes if value != scale_class]
    filters = [rf"(?:{'|'.join(whole)})/.*"] if whole else []
    filters.extend(re.escape(test_id) for test_id in selected if class_name(test_id) == scale_class)
    return rf"^(?:{'|'.join(filters)})$", classes


def parse_xctest_records(
    raw_streams: Iterable[tuple[str, bytes]],
) -> tuple[dict[str, list[str]], list[dict[str, Any]]]:
    records: dict[str, list[str]] = {}
    errors: list[dict[str, Any]] = []
    for stream_name, raw in raw_streams:
        try:
            decoded = raw.decode("utf-8", errors="strict")
        except UnicodeDecodeError as error:
            errors.append({
                "byteEnd": error.end,
                "byteStart": error.start,
                "reason": "invalid UTF-8",
                "stream": stream_name,
            })
            continue
        for line_number, line in enumerate(decoded.splitlines(), start=1):
            candidate = line.strip()
            match = XCTEST_CASE.fullmatch(candidate)
            if match is None and "Test Case '-[" in candidate:
                # XCTest writes to the same stream as tests. A test's final
                # print without a newline can prefix the terminal record.
                # Accept only a complete terminal record at the line's end;
                # never infer a start from arbitrary test output.
                suffix = candidate[candidate.rfind("Test Case '-["):]
                prefixed = XCTEST_CASE.fullmatch(suffix)
                if prefixed is not None and prefixed.group("status") != "started":
                    match = prefixed
            if match is not None:
                is_start = match.group("status") == "started"
                has_duration = match.group("suffix") != "."
                if is_start == has_duration:
                    match = None
            if match is None:
                if candidate.startswith("Test Case "):
                    errors.append({
                        "line": line,
                        "lineNumber": line_number,
                        "reason": "malformed XCTest case record",
                        "stream": stream_name,
                    })
                continue
            test_id = f"{match.group('class')}/{match.group('method')}"
            records.setdefault(test_id, []).append(match.group("status"))
    return records, errors


def balanced_events(events: Iterable[str]) -> bool:
    open_starts = 0
    for event in events:
        if event == "started":
            open_starts += 1
        else:
            if open_starts == 0:
                return False
            open_starts -= 1
    return open_starts == 0


def reconcile(expected: Iterable[str], records: dict[str, list[str]]) -> dict[str, Any]:
    expected_set = set(expected)
    observed_set = set(records)
    statuses: dict[str, dict[str, Any]] = {}
    missing: list[str] = []
    failed: list[str] = []
    conflicting: list[str] = []
    unbalanced: list[str] = []

    for test_id in sorted(observed_set):
        events = records[test_id]
        terminals = [event for event in events if event != "started"]
        terminal_kinds = sorted(set(terminals))
        balanced = balanced_events(events)
        if not balanced:
            unbalanced.append(test_id)
        if "failed" in terminal_kinds:
            outcome = "failed"
            failed.append(test_id)
        elif not balanced:
            outcome = "unbalanced"
        elif len(terminal_kinds) > 1:
            outcome = "conflicting"
            conflicting.append(test_id)
        elif terminal_kinds:
            outcome = terminal_kinds[0]
        else:
            outcome = "started-only"
        statuses[test_id] = {
            "events": events,
            "balanced": balanced,
            "outcome": outcome,
            "recordCount": len(events),
        }

    for test_id in sorted(expected_set):
        outcome = statuses.get(test_id, {}).get("outcome")
        if outcome not in ("passed", "skipped", "failed") or not statuses[test_id]["balanced"]:
            missing.append(test_id)

    unexpected = sorted(observed_set - expected_set)
    covered = sorted(
        test_id
        for test_id in expected_set
        if statuses.get(test_id, {}).get("outcome") in ("passed", "skipped", "failed")
        and statuses[test_id]["balanced"]
    )
    outcome_counts: dict[str, int] = {}
    for value in statuses.values():
        outcome = value["outcome"]
        outcome_counts[outcome] = outcome_counts.get(outcome, 0) + 1

    return {
        "coveredExpectedCount": len(covered),
        "failed": failed,
        "missing": missing,
        "outcomeCounts": dict(sorted(outcome_counts.items())),
        "statuses": statuses,
        "unexpected": unexpected,
        "conflicting": conflicting,
        "unbalanced": unbalanced,
    }


def run_command(command: list[str], stdout_path: Path, stderr_path: Path) -> dict[str, Any]:
    started_at = utc_now()
    start = time.monotonic()
    return_code: int | None = None
    launch_error: str | None = None
    with stdout_path.open("wb") as stdout_file, stderr_path.open("wb") as stderr_file:
        try:
            completed = subprocess.run(
                command,
                cwd=REPOSITORY_ROOT,
                stdin=subprocess.DEVNULL,
                stdout=stdout_file,
                stderr=stderr_file,
                check=False,
            )
            return_code = completed.returncode
        except OSError as error:
            launch_error = f"{type(error).__name__}: {error}"
    return {
        "command": command,
        "durationSeconds": round(time.monotonic() - start, 6),
        "finishedAt": utc_now(),
        "launchError": launch_error,
        "returnCode": return_code,
        "startedAt": started_at,
        "stderr": str(stderr_path),
        "stdout": str(stdout_path),
    }


def unexecuted_group(name: str, reason: str, expected: list[str]) -> dict[str, Any]:
    regex, classes = anchored_class_filter(expected) if expected else ("", [])
    return {
        "classFilter": regex,
        "classes": classes,
        "command": None,
        "expected": expected,
        "expectedCount": len(expected),
        "group": name,
        "reason": reason,
        "reconciliation": None,
        "success": False,
    }


def planned_skip_exit(execution: dict[str, Any], stdout: bytes, stderr: bytes,
                      reconciliation: dict[str, Any]) -> bool:
    """Recognize a completed XCTest run with skips and a SwiftPM wrapper exit 1."""
    if execution["returnCode"] != 1:
        return False
    skipped = reconciliation["outcomeCounts"].get("skipped", 0)
    if not skipped or reconciliation["failed"]:
        return False
    lines = stdout.splitlines()
    suite_end = [index for index, line in enumerate(lines)
                 if line.startswith(b"Test Suite 'Selected tests' passed at ")]
    if len(suite_end) != 1 or suite_end[0] + 1 >= len(lines):
        return False
    actual = reconciliation["coveredExpectedCount"]
    expected = (rb"\s*Executed " + str(actual).encode() + rb" tests?, with " +
                str(skipped).encode() + rb" tests? skipped and 0 failures \(0 unexpected\) in [0-9.]+ \([0-9.]+\) seconds")
    if not re.fullmatch(expected, lines[suite_end[0] + 1]):
        return False
    fatal_lines = (b"error:", b"fatal error:", b"signal ", b"note: some test targets reported failures:")
    return not any(line.strip().lower().startswith(fatal_lines)
                   for line in lines + stderr.splitlines())


def run_group(name: str, expected: list[str], output_dir: Path, build_system: str | None) -> dict[str, Any]:
    regex, classes = anchored_class_filter(expected)
    stdout_path = output_dir / f"{name}.stdout.log"
    stderr_path = output_dir / f"{name}.stderr.log"
    command = [
        "swift",
        "test",
        "--package-path",
        PACKAGE_PATH,
        *(["--build-system", build_system] if build_system else []),
        "--skip-build",
        "--jobs",
        "1",
        "--filter",
        regex,
    ]
    execution = run_command(command, stdout_path, stderr_path)
    stdout, stderr = stdout_path.read_bytes(), stderr_path.read_bytes()
    records, output_errors = parse_xctest_records((("stdout", stdout), ("stderr", stderr)))
    reconciliation = reconcile(expected, records)
    normalized_skip = planned_skip_exit(execution, stdout, stderr, reconciliation)
    success = (
        (execution["returnCode"] == 0 or normalized_skip)
        and execution["launchError"] is None
        and not reconciliation["failed"]
        and not reconciliation["missing"]
        and not reconciliation["unexpected"]
        and not reconciliation["conflicting"]
        and not reconciliation["unbalanced"]
        and not output_errors
    )
    return {
        "classFilter": regex,
        "classes": classes,
        "execution": execution,
        "expected": expected,
        "expectedCount": len(expected),
        "group": name,
        "outputErrors": output_errors,
        "plannedSkipExitNormalized": normalized_skip,
        "reconciliation": reconciliation,
        "success": success,
    }


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description=(
            "Run the complete macOS Swift test inventory in fresh, sequential "
            "processes. Fixed-descriptor tests and the chat-sync peak RSS case "
            "get separate processes."
        ),
        epilog=(
            "--inventory assumes the supplied inventory came from the same unchanged "
            "build. The harness records that input and makes no freshness claim. "
            "Terminating only the harness PID does not own or drain descendant native "
            "test processes; verify they have settled before another run."
        ),
    )
    parser.add_argument(
        "--output-dir",
        required=True,
        type=Path,
        help="new directory for raw logs and machine-readable reconciliation evidence",
    )
    parser.add_argument(
        "--inventory",
        type=Path,
        help="optional existing `swift test ... list` output for the unchanged build",
    )
    parser.add_argument(
        "--build-system", choices=("native", "swiftbuild"),
        help="SwiftPM build engine; omission keeps the toolchain default",
    )
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(sys.argv[1:] if argv is None else argv)
    output_dir = args.output_dir.expanduser().resolve()
    try:
        output_dir.mkdir(parents=True, exist_ok=False)
    except OSError as error:
        print(f"error: cannot create output directory {output_dir}: {error}", file=sys.stderr)
        return 2

    failures: list[str] = []
    report: dict[str, Any] = {
        "buildSystem": args.build_system or "toolchain-default",
        "completedAt": None,
        "failures": failures,
        "groups": {},
        "outputDirectory": str(output_dir),
        "packagePath": PACKAGE_PATH,
        "repositoryRoot": str(REPOSITORY_ROOT),
        "interruptionContract": (
            "Terminating only this harness PID does not own or drain descendant native "
            "test processes; before another run, the caller must retain and verify those "
            "processes have settled."
        ),
        "schemaVersion": SCHEMA_VERSION,
        "startedAt": utc_now(),
        "success": False,
    }

    inventory_raw: bytes
    inventory_metadata: dict[str, Any]
    if args.inventory is not None:
        inventory_path = args.inventory.expanduser().resolve()
        try:
            inventory_raw = inventory_path.read_bytes()
            (output_dir / "inventory-provided.raw.txt").write_bytes(inventory_raw)
            inventory_metadata = {
                "inventoryGeneratedThisRun": False,
                "mode": "provided",
                "source": str(inventory_path),
            }
        except OSError as error:
            failures.append(f"cannot read supplied inventory: {error}")
            inventory_raw = b""
            inventory_metadata = {
                "inventoryGeneratedThisRun": False,
                "mode": "provided",
                "source": str(inventory_path),
            }
    else:
        stdout_path = output_dir / "inventory-list.stdout.log"
        stderr_path = output_dir / "inventory-list.stderr.log"
        command = ["swift", "test", "--package-path", PACKAGE_PATH,
                   *(["--build-system", args.build_system] if args.build_system else []), "list"]
        execution = run_command(command, stdout_path, stderr_path)
        inventory_raw = stdout_path.read_bytes()
        inventory_metadata = {
            "execution": execution,
            "inventoryGeneratedThisRun": True,
            "mode": "generated",
            "source": str(stdout_path),
        }
        if execution["launchError"] is not None or execution["returnCode"] != 0:
            failures.append("inventory command failed")

    inventory, duplicates, inventory_errors = parse_inventory(inventory_raw)
    unique_inventory = sorted(set(inventory))
    (output_dir / "inventory.txt").write_text(
        "".join(f"{test_id}\n" for test_id in unique_inventory), encoding="utf-8"
    )
    inventory_metadata.update(
        {
            "duplicates": duplicates,
            "errors": inventory_errors,
            "rawSHA256": sha256_bytes(inventory_raw),
            "testCount": len(unique_inventory),
        }
    )
    report["inventory"] = inventory_metadata
    write_json(output_dir / "inventory.json", {
        "duplicates": duplicates,
        "errors": inventory_errors,
        "testIDs": unique_inventory,
    })
    if duplicates:
        failures.append(f"inventory contains {len(duplicates)} duplicate test IDs")
    if inventory_errors:
        failures.append(f"inventory contains {len(inventory_errors)} malformed records")
    if not unique_inventory:
        failures.append("inventory contains no recognized test IDs")

    partitions = partition_inventory(unique_inventory)
    sets = [set(partitions[name]) for name in GROUPS]
    union = set().union(*sets)
    disjoint = sum(map(len, sets)) == len(union)
    partition_valid = (
        disjoint
        and union == set(unique_inventory)
        and all(partitions[name] for name in GROUPS)
        and partitions["chat-sync-scale"] == [CHAT_SYNC_SCALE_CASE]
    )
    partition_report = {
        "disjoint": disjoint,
        "fixedDescriptorClassRule": "class leaf starts with SourceSave or equals ProjectFileWriteWorkerTests",
        "isolatedChatSyncScaleCase": CHAT_SYNC_SCALE_CASE,
        "groups": {
            name: {
                "classes": sorted({class_name(value) for value in partitions[name]}),
                "testCount": len(partitions[name]),
            }
            for name in GROUPS
        },
        "unionEqualsInventory": union == set(unique_inventory),
        "valid": partition_valid,
    }
    report["partition"] = partition_report
    if not partition_valid:
        failures.append("inventory did not produce nonempty, disjoint, exhaustive partitions including the chat-sync scale case")

    if failures:
        for name in GROUPS:
            group_report = unexecuted_group(
                name, "inventory or partition validation failed", partitions[name]
            )
            report["groups"][name] = group_report
            write_json(output_dir / f"{name}.json", group_report)
    else:
        # Deliberately sequential and unconditional so a failure does not
        # prevent collection of the other groups' evidence.
        for name in GROUPS:
            group_report = run_group(name, partitions[name], output_dir, args.build_system)
            report["groups"][name] = group_report
            write_json(output_dir / f"{name}.json", group_report)
            if not group_report["success"]:
                result = group_report["reconciliation"]
                code = group_report["execution"]["returnCode"]
                unfinished = result["unbalanced"]
                details = ", ".join(
                    f"{len(result[key])} {key}"
                    for key in ("failed", "missing", "unbalanced", "unexpected", "conflicting")
                )
                errors = len(group_report["outputErrors"])
                failure = f"{name} group failed: SwiftPM exit {code}; {details}, {errors} output errors"
                if unfinished:
                    failure += f"; first unbalanced case: {unfinished[0]}"
                if launch_error := group_report["execution"]["launchError"]:
                    failure += f"; {launch_error}"
                failures.append(failure)

    report["completedAt"] = utc_now()
    report["success"] = not failures
    write_json(output_dir / "report.json", report)
    summary = {
        "failures": failures,
        "fixedDescriptorTests": len(partitions["fixed-descriptor"]),
        "chatSyncScaleTests": len(partitions["chat-sync-scale"]),
        "inventoryTests": len(unique_inventory),
        "remainingTests": len(partitions["remaining"]),
        "report": str(output_dir / "report.json"),
        "success": report["success"],
    }
    print(json.dumps(summary, sort_keys=True))
    return 0 if report["success"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
