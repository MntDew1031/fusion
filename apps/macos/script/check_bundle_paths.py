#!/usr/bin/env python3
"""Check the bytes shipped in an app bundle without printing their contents."""

import argparse
import hashlib
import mmap
import os
import re
import stat

from verify_signed_node import OFFICIAL_NODE_SHA256, verify_signed_node
from collections import Counter


HOME_PATH = re.compile(rb"/(?:Users|home)/[^/\x00-\x1f\\\"'<>$(){}\[\]]{1,255}/")
# The APFS system firmlink is used by the app's sandbox profiles.
VOLUME_PATH = re.compile(rb"(?<!/System)/Volumes/[^/\x00-\x1f\x22\x27\x5c<>$(){}\[\]]+")
BUILD_DIRECTORY = re.compile(
    rb"fusion-build-worktrees|obsidian(?: |%20)vault|ai(?: |%20)memory"
    rb"|(?<![\w-])(?:claude_mem|ai_mem)(?![\w-])",
    re.IGNORECASE,
)
MACH_O_MAGICS = {
    b"\xfe\xed\xfa\xce", b"\xce\xfa\xed\xfe", b"\xfe\xed\xfa\xcf", b"\xcf\xfa\xed\xfe",
    b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca", b"\xca\xfe\xba\xbf", b"\xbf\xba\xfe\xca",
}


OFFICIAL_NODE_PATH = os.path.join("Contents", "Resources", "Updater", "fusion-node")


def scan_bundle(bundle, build_root, unsigned_mac_app=False, signed_mac_app=False):
    counts = Counter()
    verified_signed_node = False
    patterns = {
        "home_paths": HOME_PATH,
        "volume_paths": VOLUME_PATH,
        "build_directories": BUILD_DIRECTORY,
    }
    if build_root:
        path = os.fsencode(os.path.abspath(build_root))
        patterns["build_root_paths"] = re.compile(re.escape(path + b"/"))

    def scan(data, exact_official_node=False):
        hits = 0
        for name, pattern in patterns.items():
            matches = sum(1 for _ in pattern.finditer(data))
            if exact_official_node and name == "home_paths":
                counts["official_node_home_paths"] += matches
                continue
            counts[name] += matches
            hits += matches
        return bool(hits)

    def scan_entry(directory, parent, name, relative_path):
        nonlocal verified_signed_node
        info = os.stat(name, dir_fd=parent, follow_symlinks=False)
        affected = scan(os.fsencode(name))
        if stat.S_ISLNK(info.st_mode):
            counts["links"] += 1
            affected |= scan(os.fsencode(os.readlink(name, dir_fd=parent)))
        elif stat.S_ISREG(info.st_mode):
            counts["files"] += 1
            descriptor = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=parent)
            try:
                opened = os.fstat(descriptor)
                if not stat.S_ISREG(opened.st_mode) or (opened.st_dev, opened.st_ino) != (info.st_dev, info.st_ino):
                    counts["errors"] += 1
                elif opened.st_size:
                    with mmap.mmap(descriptor, 0, access=mmap.ACCESS_READ) as data:
                        counts["mach_o"] += data[:4] in MACH_O_MAGICS
                        exact_official_node = False
                        if (unsigned_mac_app or signed_mac_app) and relative_path == OFFICIAL_NODE_PATH:
                            digest = hashlib.sha256(data).hexdigest()
                            if signed_mac_app:
                                verified_signed_node = verify_signed_node(os.path.join(directory, name), digest)
                                exact_official_node = verified_signed_node
                            else:
                                exact_official_node = digest == OFFICIAL_NODE_SHA256
                        affected |= scan(data, exact_official_node)
            finally:
                os.close(descriptor)
        elif stat.S_ISDIR(info.st_mode):
            counts["directories"] += 1
        else:
            counts["errors"] += 1
        counts["affected_entries"] += affected

    def failed(_):
        counts["errors"] += 1

    try:
        if not stat.S_ISDIR(os.stat(bundle, follow_symlinks=False).st_mode):
            failed(None)
        else:
            for directory, directories, files, parent in os.fwalk(bundle, onerror=failed, follow_symlinks=False):
                for name in directories + files:
                    try:
                        relative_path = os.path.relpath(os.path.join(directory, name), bundle)
                        scan_entry(directory, parent, name, relative_path)
                    except (OSError, ValueError):
                        failed(None)
    except (OSError, ValueError):
        failed(None)
    if signed_mac_app and not verified_signed_node:
        counts["errors"] += 1
    return counts


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("bundle")
    parser.add_argument("--build-root")
    mac = parser.add_mutually_exclusive_group()
    mac.add_argument("--unsigned-mac-app", action="store_true")
    mac.add_argument("--signed-mac-app", action="store_true")
    args = parser.parse_args()
    if (args.unsigned_mac_app or args.signed_mac_app) and os.path.basename(os.path.abspath(args.bundle)) != "Fusion.app":
        parser.error("Mac app mode requires a Fusion.app root")
    counts = scan_bundle(args.bundle, args.build_root, args.unsigned_mac_app, args.signed_mac_app)
    fields = ("files", "mach_o", "directories", "links", "home_paths", "volume_paths", "build_directories",
              "build_root_paths", "official_node_home_paths", "affected_entries", "errors")
    print(" ".join(f"{field}={counts[field]}" for field in fields))
    return int(bool(counts["affected_entries"] or counts["errors"]))


if __name__ == "__main__":
    raise SystemExit(main())
