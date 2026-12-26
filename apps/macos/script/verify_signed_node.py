#!/usr/bin/env python3
"""Verify that release signing preserved the pinned Node executable payload."""

import argparse
import hashlib
import os
from pathlib import Path
import re
import shutil
import stat
import struct
import subprocess
import tempfile


OFFICIAL_NODE_SHA256 = "ba7073582822078d8c90bca3facacc46690bc5366fab4b815aeef9148cd6e854"
# Derived from the exact archive member with its signature removed and the
# retired signature allocation removed from the __LINKEDIT virtual size.
OFFICIAL_NODE_PAYLOAD_SHA256 = "c89de5d4b6a6d6961f742277ca71494c535a32ff7f09e6bde860ac49c43436ad"
PAGE_SIZE = 0x4000
MAX_NODE_BYTES = 256 * 1024 * 1024


def file_sha256(path):
    digest = hashlib.sha256()
    with open(path, "rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def unsigned_payload_sha256(path):
    digest = hashlib.sha256()
    with open(path, "rb") as stream:
        file_size = os.fstat(stream.fileno()).st_size
        header = stream.read(32)
        if len(header) != 32:
            raise ValueError("Incomplete Mach-O header")
        magic, cpu, _, file_type, count, command_bytes, _, _ = struct.unpack("<8I", header)
        if (magic, cpu, file_type) != (0xFEEDFACF, 0x0100000C, 2):
            raise ValueError("Expected a thin arm64 Mach-O executable")
        if not 0 < count <= 128 or not 8 * count <= command_bytes <= 8192:
            raise ValueError("Unexpected Mach-O command table")
        commands = stream.read(command_bytes)
        cursor = 0
        linkedit = None
        for _ in range(count):
            if cursor + 8 > len(commands):
                raise ValueError("Incomplete load command")
            command, size = struct.unpack_from("<II", commands, cursor)
            if size < 8 or size % 8 or cursor + size > len(commands):
                raise ValueError("Invalid load command length")
            if command == 0x1D:
                raise ValueError("Comparison copy still has a signature")
            if command == 0x19 and size >= 72 and commands[cursor + 8:cursor + 24] == b"__LINKEDIT\0\0\0\0\0\0":
                if linkedit is not None:
                    raise ValueError("Multiple link-edit segments")
                _, virtual_size, offset, length, _, _, sections, _ = struct.unpack_from("<4Q4I", commands, cursor + 24)
                aligned = (length + PAGE_SIZE - 1) & ~(PAGE_SIZE - 1)
                if (size != 72 or sections != 0 or offset < 32 + command_bytes or offset + length != file_size
                        or not length or virtual_size % PAGE_SIZE or not aligned <= virtual_size <= aligned + 8 * 1024 * 1024):
                    raise ValueError("Unexpected link-edit segment bounds")
                linkedit = (cursor + 32, aligned)
            cursor += size
        if cursor != len(commands) or linkedit is None:
            raise ValueError("Missing exact Mach-O link-edit segment")

        at, aligned = linkedit
        digest.update(header)
        digest.update(commands[:at])
        digest.update(struct.pack("<Q", aligned))
        digest.update(commands[at + 8:])
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def verify_signed_node(path, expected_sha256):
    if not re.fullmatch(r"[0-9a-f]{64}", expected_sha256):
        return False
    try:
        input_fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(input_fd, "rb") as source, tempfile.TemporaryDirectory(prefix="fusion-node-signature-") as temporary:
            info = os.fstat(source.fileno())
            if not stat.S_ISREG(info.st_mode) or not 0 < info.st_size <= MAX_NODE_BYTES:
                return False
            copy = Path(temporary) / "fusion-node"
            with copy.open("xb") as target:
                shutil.copyfileobj(source, target, 1024 * 1024)
            copy.chmod(0o700)
            if copy.stat().st_size != info.st_size or file_sha256(copy) != expected_sha256:
                return False
            for option in ("--verify", "--remove-signature"):
                arguments = ["/usr/bin/codesign", option]
                if option == "--verify":
                    arguments.append("--strict")
                subprocess.run([*arguments, copy], check=True, capture_output=True, timeout=30)
            return unsigned_payload_sha256(copy) == OFFICIAL_NODE_PAYLOAD_SHA256
    except (OSError, ValueError, struct.error, subprocess.SubprocessError):
        return False


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("path")
    parser.add_argument("sha256")
    args = parser.parse_args()
    raise SystemExit(0 if verify_signed_node(args.path, args.sha256) else 1)
