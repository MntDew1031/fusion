#!/usr/bin/env python3
"""Check the bytes shipped in an app bundle without printing their contents."""

import argparse
import mmap
import os
import re
import stat
from collections import Counter


HOME_PATH = re.compile(rb"/(?:Users|home)/[^/\x00-\x1f\\\"'<>$(){}\[\]]{1,255}/")
BUILD_DIRECTORY = re.compile(
    rb"fusion-build-worktrees|obsidian(?: |%20)vault|ai(?: |%20)memory"
    rb"|(?<![\w-])(?:claude_mem|ai_mem)(?![\w-])",
    re.IGNORECASE,
)
MACH_O_MAGICS = {
    b"\xfe\xed\xfa\xce", b"\xce\xfa\xed\xfe", b"\xfe\xed\xfa\xcf", b"\xcf\xfa\xed\xfe",
    b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca", b"\xca\xfe\xba\xbf", b"\xbf\xba\xfe\xca",
}


def scan_bundle(bundle, build_root):
    counts = Counter()
    patterns = {"home_paths": HOME_PATH, "build_directories": BUILD_DIRECTORY}
    if build_root:
        path = os.fsencode(os.path.abspath(build_root))
        patterns["build_root_paths"] = re.compile(re.escape(path + b"/"))

    def scan(data):
        hits = 0
        for name, pattern in patterns.items():
            matches = sum(1 for _ in pattern.finditer(data))
            counts[name] += matches
            hits += matches
        return bool(hits)

    def scan_entry(parent, name):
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
                        affected |= scan(data)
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
            for _, directories, files, parent in os.fwalk(bundle, onerror=failed, follow_symlinks=False):
                for name in directories + files:
                    try:
                        scan_entry(parent, name)
                    except (OSError, ValueError):
                        failed(None)
    except (OSError, ValueError):
        failed(None)
    return counts


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("bundle")
    parser.add_argument("--build-root")
    args = parser.parse_args()
    counts = scan_bundle(args.bundle, args.build_root)
    fields = ("files", "mach_o", "directories", "links", "home_paths", "build_directories",
              "build_root_paths", "affected_entries", "errors")
    print(" ".join(f"{field}={counts[field]}" for field in fields))
    return int(bool(counts["affected_entries"] or counts["errors"]))


if __name__ == "__main__":
    raise SystemExit(main())
