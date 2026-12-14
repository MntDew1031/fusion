#!/usr/bin/env python3
"""Keep audited compiler diagnostics and SwiftPM fallbacks independent of the build host."""

import mmap
import os
import re
import stat
import struct
import sys

from normalize_pinned_node import text_cstrings


DIAGNOSTIC_FILES = {
    b"apps/macos/Sources/FusionMac/Runtime/Browser/BrowserDownloadFinalizer.swift",
    b"apps/macos/Sources/FusionMac/Runtime/Git/NativeGitRepositoryControls.swift",
    b"apps/macos/Sources/FusionMac/Runtime/LanguageServices/NativeLanguageServiceConnection.swift",
    b"apps/macos/Sources/FusionMac/Runtime/Process/NativeOwnedDuplexProcess.swift",
    b"apps/macos/Sources/FusionMac/Runtime/Projects/ProjectFileWriteCoordinator.swift",
    b"apps/macos/Sources/FusionMac/Runtime/Projects/ProjectFileWriteProjectGrant.swift",
    b"apps/macos/Sources/FusionMac/Views/FusionSettingsView.swift",
    b"apps/macos/TerminalSpike/renderer/.build-deps/SwiftTerm/Sources/SwiftTerm/Apple/Metal/MetalTerminalRenderer.swift",
    b"apps/macos/TerminalSpike/renderer/Sources/FusionTerminalRenderer/RetainedTerminalRenderer.swift",
}
SCRATCH_BUNDLE_FALLBACKS = {
    b"arm64-apple-macosx/debug/FusionMac_FusionMac.bundle",
    b"arm64-apple-macosx/debug/SwiftTerm_SwiftTerm.bundle",
}
BUNDLE_FALLBACKS = {b"apps/macos/.build/" + path for path in SCRATCH_BUNDLE_FALLBACKS}


def normalize(executable, build_root):
    build_prefix = os.fsencode(os.path.realpath(build_root)) + b"/"
    fallbacks_by_prefix = {build_prefix: BUNDLE_FALLBACKS}
    scratch_root = os.environ.get("FUSION_SWIFTPM_SCRATCH")
    if scratch_root:
        scratch_prefix = os.fsencode(os.path.realpath(scratch_root)) + b"/"
        fallbacks_by_prefix.setdefault(scratch_prefix, set()).update(SCRATCH_BUNDLE_FALLBACKS)
    prefixes = sorted(fallbacks_by_prefix, key=len, reverse=True)
    if any(len(prefix) < len(b"/var/empty/") for prefix in prefixes):
        raise ValueError("Unexpected build root")
    build_paths = re.compile(b"|".join(map(re.escape, prefixes)))
    flags = os.O_RDWR | os.O_NOFOLLOW | os.O_NONBLOCK
    fd = os.open(executable, flags)
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            raise ValueError("Swift executable must be a regular file")
        with mmap.mmap(fd, 0, access=mmap.ACCESS_WRITE) as image:
            start, stop = text_cstrings(image)
            matches = []
            for match in build_paths.finditer(image, start, stop):
                prefix = match[0]
                end = image.find(b"\0", match.end(), stop)
                if end < 0 or (match.start() != start and image[match.start() - 1] != 0):
                    raise ValueError("Unexpected checkout reference in Swift strings")
                relative = image[match.end():end]
                if prefix == build_prefix and relative in DIAGNOSTIC_FILES:
                    replacement = b"./"
                elif relative in fallbacks_by_prefix[prefix]:
                    # Packaged resources resolve relative to the app. A missing
                    # resource must never fall back to another user's checkout.
                    replacement = b"/var/empty/"
                else:
                    raise ValueError("Unreviewed checkout path in Swift strings")
                matches.append((match.start(), match.end(), replacement.ljust(len(prefix), b"/")))
            # Retain source suffix offsets and string lengths used by compiled
            # diagnostics. The bundle gate also checks every other section.
            for lo, hi, replacement in matches:
                image[lo:hi] = replacement
            image.flush()
            return len(matches)
    finally:
        os.close(fd)


if __name__ == "__main__":
    if len(sys.argv) != 3:
        raise SystemExit("Expected a staged Swift executable and build root")
    try:
        print(f"swift_diagnostic_and_fallback_paths={normalize(*sys.argv[1:])}")
    except ValueError as error:
        raise SystemExit(str(error)) from None
    except (OSError, struct.error):
        raise SystemExit("Could not normalize the staged Swift executable") from None
