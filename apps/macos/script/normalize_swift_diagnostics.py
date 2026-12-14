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
BUNDLE_FALLBACKS = {
    b"apps/macos/.build/arm64-apple-macosx/debug/FusionMac_FusionMac.bundle",
    b"apps/macos/.build/arm64-apple-macosx/debug/SwiftTerm_SwiftTerm.bundle",
}


def normalize(executable, build_root):
    prefix = os.fsencode(os.path.realpath(build_root)) + b"/"
    if len(prefix) < len(b"/var/empty/"):
        raise ValueError("Unexpected build root")
    flags = os.O_RDWR | os.O_NOFOLLOW | os.O_NONBLOCK
    fd = os.open(executable, flags)
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            raise ValueError("Swift executable must be a regular file")
        with mmap.mmap(fd, 0, access=mmap.ACCESS_WRITE) as image:
            start, stop = text_cstrings(image)
            matches = []
            for match in re.compile(re.escape(prefix)).finditer(image, start, stop):
                end = image.find(b"\0", match.end(), stop)
                if end < 0 or (match.start() != start and image[match.start() - 1] != 0):
                    raise ValueError("Unexpected checkout reference in Swift strings")
                relative = image[match.end():end]
                if relative in DIAGNOSTIC_FILES:
                    replacement = b"./"
                elif relative in BUNDLE_FALLBACKS:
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
