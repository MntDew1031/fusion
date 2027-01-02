#!/usr/bin/env python3
"""Stamp release metadata and check package track, executable markers and DMG builds."""
import argparse
import hashlib
import mmap
from pathlib import Path
import plistlib
import re
import subprocess
import sys


MODEL_PURPOSE = "Fusion connects to self-hosted AI model servers that you configure on your local network."
BETA_PURPOSE = MODEL_PURPOSE + " When you turn on Linked Macs, Fusion also finds and pairs with another Mac on your home network."
SERVICES = ["_fusion-pair._tcp", "_fusion-peer._tcp"]
BETA_MARKERS = (
    b"settings.linkedMacs.allow", b"NativeMacPeerFirstPair", b"NativeMacLinkedDevices",
    b"NativeMacApplicationSession", b"NativeMacLinkedChatClient", b"device-link-mac-fallback-pause-v1",
)
QA_MARKERS = (
    b"--mac-peer-first-pair", b"--mac-peer-loopback-proof", b"FUSION_MAC_LINK_WORKSPACE_ROLE",
    b"FUSION_MAC_LINK_WORKSPACE_ROOT", b"NativeMacPeerTwoAppProofApp", b"NativeMacPeerFirstPairQA",
    b"joined-mac-fixture@example.test", b"workspace-capture", b"joinedProofGrant",
)


def check_plist(path, track, stamp=False):
    if not path.is_file() or path.is_symlink():
        raise ValueError("expected a regular Info.plist")
    info = plistlib.loads(path.read_bytes())
    if not isinstance(info, dict):
        raise ValueError("expected a property list dictionary")
    if stamp:
        if ("FusionBuildTrack" in info or "NSBonjourServices" in info or
                info.get("NSLocalNetworkUsageDescription") != MODEL_PURPOSE):
            raise ValueError("expected an unstamped source plist with the model network purpose")
        info["FusionBuildTrack"] = track
        if track == "beta":
            info["NSBonjourServices"] = SERVICES
        path.write_bytes(plistlib.dumps(info, sort_keys=False))
        return check_plist(path, track)
    if info.get("FusionBuildTrack") != track:
        raise ValueError(f"embedded build track must match {track}")
    if info.get("NSLocalNetworkUsageDescription") != MODEL_PURPOSE:
        raise ValueError(f"incorrect {track} local network purpose")
    if track == "beta":
        if info.get("NSBonjourServices") != SERVICES:
            raise ValueError("incorrect Beta Bonjour services")
    elif "NSBonjourServices" in info:
        raise ValueError("Stable cannot declare Bonjour services")
    return info


def check_localized_network_purpose(bundle, track, stamp=False):
    resources = bundle / "Contents" / "Resources"
    for directory in (bundle, bundle / "Contents", resources):
        if not directory.is_dir() or directory.is_symlink():
            raise ValueError("expected regular app bundle resource directories")
    language = resources / "en.lproj"
    localized = language / "InfoPlist.strings"
    if language.is_symlink() or localized.is_symlink():
        raise ValueError("localized network purpose cannot be symbolic")
    if track == "stable":
        if localized.exists():
            raise ValueError("Stable must not override the network purpose")
        return
    if track != "beta":
        raise ValueError("invalid build track")
    if stamp:
        language.mkdir(exist_ok=True)
        with localized.open("xb") as output:
            output.write(plistlib.dumps({"NSLocalNetworkUsageDescription": BETA_PURPOSE}))
    if not language.is_dir() or not localized.is_file():
        raise ValueError("Beta localized network purpose is missing")
    if plistlib.loads(localized.read_bytes()) != {"NSLocalNetworkUsageDescription": BETA_PURPOSE}:
        raise ValueError("incorrect Beta localized network purpose")


def check_executable(path, track):
    if not path.is_file() or path.is_symlink() or path.stat().st_size == 0:
        raise ValueError("expected a nonempty regular executable")
    with path.open("rb") as file, mmap.mmap(file.fileno(), 0, access=mmap.ACCESS_READ) as data:
        for marker in QA_MARKERS:
            if data.find(marker) >= 0:
                raise ValueError(f"QA marker found in {track} executable: {marker!r}")
        for marker in BETA_MARKERS:
            if (data.find(marker) >= 0) != (track == "beta"):
                raise ValueError(f"unexpected {track} executable marker result for {marker!r}")
        if track == "stable":
            for marker in (b"NativeMacPeer", b"NativeMacLinked", b"Linked Macs", b"Allow linked Macs",
                           b"settings.linkedMacs.", b"device-link-mac-fallback-v1", *[s.encode() for s in SERVICES]):
                if data.find(marker) >= 0:
                    raise ValueError(f"Beta marker found in Stable executable: {marker!r}")


def source_build(path):
    matches = re.findall(r'^FUSION_EXPECTED_BUILD="([1-9][0-9]*)"$', path.read_text(), re.MULTILINE)
    if len(matches) != 1:
        raise ValueError(f"{path.name} must declare exactly one numeric Fusion build")
    return matches[0]


def disk_image_build(image, track=None):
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
        info = plistlib.loads(plist.read_bytes())
        if not isinstance(info, dict):
            raise ValueError("expected a release property list dictionary")
        # Original frozen releases predate track metadata. An explicit track
        # always requires a stamped package, including for Stable.
        if track is not None or "FusionBuildTrack" in info:
            expected_track = track if track is not None else info["FusionBuildTrack"]
            if expected_track not in ("stable", "beta"):
                raise ValueError("invalid embedded build track")
            check_plist(plist, expected_track)
            check_localized_network_purpose(plist.parent.parent, expected_track)
            executable = plist.parent / "MacOS" / "FusionMac"
            if executable.resolve() != executable:
                raise ValueError("symbolic release executable path")
            check_executable(executable, expected_track)
        return info.get("CFBundleVersion")
    finally:
        subprocess.run(["/usr/bin/hdiutil", "detach", device], check=True, stdout=subprocess.DEVNULL)


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--track", choices=("stable", "beta"))
    parser.add_argument("--plist", type=Path)
    parser.add_argument("--stamp", action="store_true")
    parser.add_argument("--executable", type=Path)
    parser.add_argument("--bundle", type=Path)
    parser.add_argument("--stamp-localization", action="store_true")
    parser.add_argument("--updater-network-digest", action="store_true")
    parser.add_argument("--packaging", type=Path)
    parser.add_argument("--exported-packaging", type=Path)
    parser.add_argument("--dmg", action="append", type=Path)
    options = parser.parse_args()
    if options.updater_network_digest:
        if len(sys.argv) != 2:
            parser.error("--updater-network-digest is a standalone operation")
        print(hashlib.sha256("\n".join([MODEL_PURPOSE, *SERVICES, ""]).encode()).hexdigest())
        return
    if options.plist or options.executable or options.stamp or options.bundle or options.stamp_localization:
        if not options.track or options.dmg or options.packaging or options.exported_packaging:
            parser.error("plist and executable verification require --track and no DMG options")
        if options.stamp and (not options.plist or options.executable):
            parser.error("--stamp requires --plist alone with --track")
        if options.stamp_localization and (not options.bundle or options.plist or options.executable or options.stamp):
            parser.error("--stamp-localization requires --bundle alone with --track")
        if options.plist:
            check_plist(options.plist, options.track, options.stamp)
        if options.executable:
            check_executable(options.executable, options.track)
        if options.bundle:
            check_localized_network_purpose(options.bundle, options.track, options.stamp_localization)
        return
    if not (options.packaging and options.exported_packaging and options.dmg):
        parser.error("DMG verification requires --packaging, --exported-packaging and --dmg")
    expected = source_build(options.packaging)
    exported = source_build(options.exported_packaging)
    if expected != exported:
        raise ValueError(f"packaging build {expected} differs from exported source build {exported}")
    for image in options.dmg:
        actual = disk_image_build(image.resolve(strict=True), options.track)
        if actual != expected:
            raise ValueError(f"{image.name} embeds build {actual!r}, expected {expected}")
    print(f"Packaging, exported source and {len(options.dmg)} DMG build(s) match {expected}.")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, plistlib.InvalidFileException, subprocess.CalledProcessError) as error:
        print(f"Release build check failed. {error}", file=sys.stderr)
        sys.exit(1)
