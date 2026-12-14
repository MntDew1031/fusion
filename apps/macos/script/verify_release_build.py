#!/usr/bin/env python3
"""Verify the build number embedded in a release disk image and its source."""
import argparse
from pathlib import Path
import plistlib
import re
import subprocess
import sys


def source_build(path):
    matches = re.findall(r'^FUSION_EXPECTED_BUILD="([1-9][0-9]*)"$', path.read_text(), re.MULTILINE)
    if len(matches) != 1:
        raise ValueError(f"{path.name} must declare exactly one numeric Fusion build")
    return matches[0]


def disk_image_build(image):
    attachment = plistlib.loads(subprocess.check_output([
        "/usr/bin/hdiutil", "attach", str(image), "-readonly", "-nobrowse", "-noautoopen", "-plist",
    ]))
    devices = attachment["system-entities"]
    device = devices[0]["dev-entry"]
    try:
        mounts = [Path(item["mount-point"]) for item in devices if "mount-point" in item]
        if len(mounts) != 1:
            raise ValueError("release disk image must expose exactly one volume")
        mount = mounts[0].resolve()
        plist = mount / "Fusion.app" / "Contents" / "Info.plist"
        if not plist.is_file() or plist.resolve() != plist:
            raise ValueError("disk image is missing its regular Fusion app Info.plist")
        with plist.open("rb") as stream:
            return plistlib.load(stream).get("CFBundleVersion")
    finally:
        subprocess.run(["/usr/bin/hdiutil", "detach", device], check=True, stdout=subprocess.DEVNULL)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--packaging", required=True, type=Path)
    parser.add_argument("--exported-packaging", required=True, type=Path)
    parser.add_argument("--dmg", required=True, action="append", type=Path)
    options = parser.parse_args()
    expected = source_build(options.packaging)
    exported = source_build(options.exported_packaging)
    if expected != exported:
        raise ValueError(f"packaging build {expected} differs from exported source build {exported}")
    for image in options.dmg:
        actual = disk_image_build(image.resolve(strict=True))
        if actual != expected:
            raise ValueError(f"{image.name} embeds build {actual!r}, expected {expected}")
    print(f"Packaging, exported source and {len(options.dmg)} DMG build(s) match {expected}.")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, plistlib.InvalidFileException, subprocess.CalledProcessError) as error:
        print(f"Release build check failed. {error}", file=sys.stderr)
        sys.exit(1)
