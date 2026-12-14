#!/usr/bin/env python3
"""Normalize build metadata in the verified Node 24.22.3 arm64 distribution."""

import hashlib
import mmap
import os
import re
import stat
import struct
import subprocess
import sys


# These are the two complete OpenSSL MODULESDIR C strings in the pinned input.
# One is the default and the other is its diagnostic display form.
MODULE_STRINGS = {
    "8bd9772c1d805e199b8c59b8ff71d8f8e923ece8c2f73c42a551baea86acdfcd": (0, 0),
    "02ef7b134e61d680c00f85a668d5b4d9a7f2d6e4577ddd561cbd7d19e4f88fee": (13, 1),
}
EMPTY_SYSTEM_DIRECTORY = b"/var/empty"


def text_cstrings(image):
    # Thin, little-endian arm64 Mach-O. Check each load command and section
    # before using a file offset. The binary is pinned before this tool runs.
    magic, cpu, _, _, commands, command_bytes, _, _ = struct.unpack_from("<8I", image)
    if magic != 0xFEEDFACF or cpu != 0x0100000C or 32 + command_bytes > len(image):
        raise ValueError("Unexpected arm64 Mach-O header")
    offset = 32
    for _ in range(commands):
        command, size = struct.unpack_from("<II", image, offset)
        if size < 8 or offset + size > 32 + command_bytes:
            raise ValueError("Invalid Mach-O load command")
        if command == 0x19 and size >= 72 and image[offset + 8:offset + 24].rstrip(b"\0") == b"__TEXT":
            section_count, = struct.unpack_from("<I", image, offset + 64)
            if 72 + 80 * section_count > size:
                raise ValueError("Invalid Mach-O section table")
            for section in range(offset + 72, offset + 72 + 80 * section_count, 80):
                if image[section:section + 16].rstrip(b"\0") == b"__cstring":
                    length, start = struct.unpack_from("<QI", image, section + 40)
                    if start > 0 and length > 0 and start + length <= len(image):
                        return start, start + length
                    raise ValueError("Invalid Mach-O string section")
        offset += size
    raise ValueError("Mach-O C strings were not found")


def rewrite_module_directory(path):
    fd = os.open(path, os.O_RDWR | os.O_NOFOLLOW)
    try:
        with mmap.mmap(fd, 0, access=mmap.ACCESS_WRITE) as image:
            start, stop = text_cstrings(image)
            found = {}
            for entry in re.compile(rb"/Users/[^\0]+").finditer(image, start, stop):
                cstring_start = image.rfind(b"\0", start, entry.start())
                cstring_start = start if cstring_start < 0 else cstring_start + 1
                original = image[cstring_start:entry.end()]
                digest = hashlib.sha256(original).hexdigest()
                if digest not in MODULE_STRINGS or digest in found:
                    raise ValueError("Unexpected Node build path")
                prefix, suffix = MODULE_STRINGS[digest]
                path_length = len(original) - prefix - suffix
                if original[prefix:prefix + 7] != b"/Users/" or path_length < len(EMPTY_SYSTEM_DIRECTORY):
                    raise ValueError("Unexpected Node module directory")
                # Preserve all string offsets. The old directory is absent on
                # customer machines. A protected empty system directory keeps
                # that behavior without making module lookup cwd-relative.
                found[digest] = (cstring_start + prefix, entry.end() - suffix,
                                 EMPTY_SYSTEM_DIRECTORY.ljust(path_length, b"/"))
            if found.keys() != MODULE_STRINGS.keys():
                raise ValueError("Pinned Node module directories were not found")
            for lo, hi, replacement in found.values():
                image[lo:hi] = replacement
            image.flush()
    finally:
        os.close(fd)


def main():
    if len(sys.argv) != 2:
        raise SystemExit("Expected one verified Node executable")
    node = sys.argv[1]
    try:
        if not stat.S_ISREG(os.stat(node, follow_symlinks=False).st_mode):
            raise ValueError("Node executable must be a regular file")
        # Drop linker debug-map paths before inspecting live C strings.
        subprocess.run(["/usr/bin/strip", "-S", node], capture_output=True, check=True)
        rewrite_module_directory(node)
    except (OSError, ValueError, struct.error, subprocess.SubprocessError) as error:
        if isinstance(error, ValueError):
            raise SystemExit(str(error)) from None
        raise SystemExit("Could not normalize the verified Node executable") from None


if __name__ == "__main__":
    main()
