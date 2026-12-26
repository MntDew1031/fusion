#!/usr/bin/env python3
"""Require the selected macOS SDK in every first-party Mach-O shipped in Fusion."""

import argparse
import plistlib
import re
import subprocess
from pathlib import Path


FIRST_PARTY = (
    "Contents/MacOS/FusionMac",
    "Contents/Helpers/FusionLanguageServiceHelper",
    "Contents/Helpers/FusionTerminalBootstrap",
    "Contents/Resources/Updater/atomic-publication",
    "Contents/Resources/Updater/update-helper",
)
# The official Node executable has a separate byte-for-byte provenance gate.
UPSTREAM_NODE = "Contents/Resources/Updater/fusion-node"
MACH_O_MAGIC = {
    bytes.fromhex(magic) for magic in (
        "feedface", "cefaedfe", "feedfacf", "cffaedfe",
        "cafebabe", "bebafeca", "cafebabf", "bfbafeca",
    )
}
VERSION = re.compile(r"[0-9]+(?:\.[0-9]+){1,2}")


def version(value):
    if not isinstance(value, str) or not VERSION.fullmatch(value):
        raise ValueError("Unrecognized macOS SDK version")
    return tuple(int(part) for part in (value + ".0").split(".")[:3])


def verify(bundle, sdk_root):
    with (sdk_root / "SDKSettings.plist").open("rb") as settings:
        metadata = plistlib.load(settings)
    if not metadata.get("CanonicalName", "").startswith("macosx"):
        raise ValueError("Build SDK is not a macOS SDK")
    expected = metadata["Version"]
    expected_version = version(expected)
    for path in sorted((bundle / "Contents").rglob("*")):
        if path.is_symlink() or not path.is_file():
            continue
        with path.open("rb") as member:
            mach_o = member.read(4) in MACH_O_MAGIC
        name = path.relative_to(bundle).as_posix()
        if mach_o and name not in (*FIRST_PARTY, UPSTREAM_NODE):
            raise ValueError(f"Unexpected Mach-O in bundle: {name}")
    for name in FIRST_PARTY:
        path = bundle / name
        if path.resolve() != path or not path.is_file():
            raise ValueError(f"Missing or redirected release executable: {name}")
        output = subprocess.check_output(["/usr/bin/xcrun", "vtool", "-show-build", path], text=True)
        # vtool emits a file header for each architecture it examines.
        slices = re.split(r"^" + re.escape(str(path)) + r"(?: \(architecture [^)]+\))?:\s*$", output, flags=re.M)[1:]
        if not slices:
            raise ValueError(f"No Mach-O slice reported: {name}")
        for fields in slices:
            platforms = re.findall(r"^\s+platform\s+(\S+)\s*$", fields, re.M)
            versions = re.findall(r"^\s+sdk\s+(\S+)\s*$", fields, re.M)
            if (re.findall(r"^\s+cmd\s+(\S+)\s*$", fields, re.M) != ["LC_BUILD_VERSION"]
                    or platforms != ["MACOS"] or len(versions) != 1):
                raise ValueError(f"Expected one macOS LC_BUILD_VERSION in every slice: {name}")
            if version(versions[0]) != expected_version:
                raise ValueError(f"{name}: linked SDK {versions[0]}, build SDK {expected}")
        print(f"{name}: macOS SDK {expected} ({len(slices)} slice(s))")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("bundle", type=Path)
    parser.add_argument("sdk_root", type=Path)
    arguments = parser.parse_args()
    try:
        verify(arguments.bundle.absolute(), arguments.sdk_root)
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"Release SDK check failed: {error}\n")
