#!/usr/bin/env python3
"""Prune only installer-owned staging and paired backup names after success."""
import argparse
import os
from pathlib import Path
import re
import stat
import sys

from private_root_cardinality import (PAIRED_NAME, directory_descriptor, identity,
                                      verified_receipt)


STAGE = re.compile(r'\.fusion-install\.[A-Za-z0-9]{6}\Z')


def owned_directory(info):
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid():
        raise ValueError('retention requires an owned real directory')


def remove_tree(parent, name, expected):
    """Unlink descendants relative to pinned directories, never following links."""
    before = os.stat(name, dir_fd=parent, follow_symlinks=False)
    owned_directory(before)
    if before.st_dev != os.fstat(parent).st_dev:
        raise ValueError('retention refuses to cross onto another volume')
    if identity(before) != expected:
        raise ValueError('retention directory identity changed')
    child = os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=parent)
    try:
        if identity(os.fstat(child)) != expected:
            raise ValueError('retention directory changed while opening')
        for leaf in os.listdir(child):
            info = os.stat(leaf, dir_fd=child, follow_symlinks=False)
            if info.st_uid != os.getuid():
                raise ValueError('retention entry belongs to another owner')
            if stat.S_ISDIR(info.st_mode):
                remove_tree(child, leaf, identity(info))
            elif stat.S_ISREG(info.st_mode) or stat.S_ISLNK(info.st_mode):
                os.unlink(leaf, dir_fd=child)
            else:
                raise ValueError('retention entry is a special file')
        if identity(os.stat(name, dir_fd=parent, follow_symlinks=False)) != expected:
            raise ValueError('retention directory changed before removal')
        os.rmdir(name, dir_fd=parent)
        os.fsync(parent)
    finally:
        os.close(child)


def backup_removals(backups, build, paired):
    if not os.path.lexists(backups):
        return []
    with directory_descriptor(backups) as directory:
        owned_directory(os.fstat(directory))
        candidates = []
        named = []
        chat_named = []
        receipts = {}
        for name in os.listdir(directory):
            match = PAIRED_NAME.fullmatch(name)
            if not match or int(match[2]) > build:
                continue
            info = os.stat(name, dir_fd=directory, follow_symlinks=False)
            row = (match[3], name, bool(match[1]), identity(info), int(match[2]))
            named.append(row)
            # An unverified or symbolic entry is not evidence of an owned backup.
            if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid():
                continue
            validation = ('scoped ' if match[1] else '') + 'opaque copies and metadata inventory'
            try:
                with directory_descriptor(backups/name) as backup:
                    if 'chats' in os.listdir(backup):
                        chat_named.append(row)
                receipts[name] = verified_receipt(backups/name, validation)
            except (OSError, ValueError):
                print(f'Retained unverified installer backup: {backups/name}', flush=True)
                continue
            candidates.append(row)
        required = []
        for eligible in ([row for row in named if not row[2]],
                         [row for row in named if not row[2] and row[4] < build],
                         [row for row in named if row[2] and paired is not None and row[1] != paired.name],
                         chat_named):
            if eligible:
                newest = max(row[0] for row in eligible)
                required += [row[1] for row in eligible if row[0] == newest]
        if any(name not in receipts for name in required):
            raise ValueError('retention requires a verified newest guard baseline')
        full = sorted((row for row in candidates if not row[2]), reverse=True)
        scoped = sorted((row for row in candidates if row[2]), reverse=True)
        keep = {row[1] for row in full[:1] + scoped[:3]}
        # Same-build recovery still uses the newest strictly earlier full baseline.
        earlier = [row for row in full if row[4] < build]
        keep.update(row[1] for row in earlier[:1])
        chat_baselines = sorted((row for row in candidates if os.path.lexists(backups/row[1]/'chats')), reverse=True)
        keep.update(row[1] for row in chat_baselines[:1])
        if paired is not None:
            if paired.parent != backups or paired.name not in receipts:
                raise ValueError('retention paired backup is not verified')
            keep.add(paired.name)
        pending = list(keep)
        while pending:
            name = pending.pop()
            receipt = receipts[name]
            for field, key in (('legacyChats', 'comparedBackup'), ('legacyChatsRetired', 'backup'),
                               ('legacyChatsRetirementPending', 'backup')):
                if field not in receipt:
                    continue
                reference = receipt[field].get(key) if isinstance(receipt[field], dict) else None
                if not isinstance(reference, str) or reference not in receipts:
                    raise ValueError('retention proof references an unavailable backup')
                if reference not in keep:
                    keep.add(reference)
                    pending.append(reference)
        return [(backups, row[1], row[3]) for row in candidates if row[1] not in keep]


def stage_removals(applications, displaced):
    with directory_descriptor(applications) as directory:
        stages = []
        for name in os.listdir(directory):
            if not STAGE.fullmatch(name):
                continue
            info = os.stat(name, dir_fd=directory, follow_symlinks=False)
            if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid():
                continue
            with directory_descriptor(applications/name) as stage:
                if set(os.listdir(stage)) != {'payload.noindex'}:
                    continue
            with directory_descriptor(applications/name/'payload.noindex') as payload:
                contents = set(os.listdir(payload))
                if contents not in (set(), {'Fusion.app'}):
                    continue
                if contents:
                    owned_directory(os.stat('Fusion.app', dir_fd=payload, follow_symlinks=False))
            stages.append((info.st_mtime_ns, name, identity(info), bool(contents)))
        bundles = sorted((row for row in stages if row[3]), reverse=True)
        keep = {row[1] for row in bundles[:1]}
        if displaced is not None:
            if displaced.parent != applications or displaced.name not in {row[1] for row in bundles}:
                raise ValueError('displaced app retention path is not an installer stage')
            keep = {displaced.name}
        return [(applications, row[1], row[2]) for row in stages if row[1] not in keep]


def prune(applications, backups, build, displaced=None, paired=None):
    # Validate the entire plan before deleting anything; preserve all proof dependencies.
    removals = backup_removals(backups, build, paired) + stage_removals(applications, displaced)
    for parent, name, expected in removals:
        with directory_descriptor(parent) as directory:
            remove_tree(directory, name, expected)
        print(f'Removed installer-owned path: {parent/name}', flush=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--applications', type=Path, required=True)
    parser.add_argument('--backups', type=Path, required=True)
    parser.add_argument('--build', type=int, required=True)
    parser.add_argument('--displaced', type=Path)
    parser.add_argument('--paired-backup', type=Path)
    args = parser.parse_args()
    try:
        if args.build <= 0:
            raise ValueError('invalid retention build')
        prune(args.applications, args.backups, args.build, args.displaced, args.paired_backup)
    except (OSError, ValueError) as error:
        print(f'Installer retention refused: {error}', file=sys.stderr)
        sys.exit(1)
