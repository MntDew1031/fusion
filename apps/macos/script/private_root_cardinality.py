#!/usr/bin/env python3
"""Refuse an app replacement after unexpected private-root disappearance."""
import argparse
from contextlib import contextmanager
import ctypes
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import sys
import uuid


ROOTS = ('chats', 'presentation', 'projects', 'source-saving',
         'local-worker/tasks', 'local-worker/tasks-v2', 'device-profile.json',
         'chatgpt-registration/registrations.json', 'accounts.json')
OPTIONAL = {'projects', 'source-saving', 'local-worker/tasks-v2', 'accounts.json'}
SCOPED_ROOTS = ('chats', 'chats-v2', 'presentation', 'projects', 'source-saving',
                'local-worker/tasks', 'local-worker/tasks-v2', 'device-profile.json')
SCOPED_OPTIONAL = {'chats', 'chats-v2', 'projects', 'source-saving', 'local-worker/tasks-v2'}
SCOPED_CITATION = re.compile(r'local-citation(?:s|-status)-[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\Z')
RETIRED_CHAT = re.compile(
    r'chats-legacy-[0-9]+-[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}\Z')
PAIRED_NAME = re.compile(r'(scoped-)?preinstall-([0-9]+)-([0-9]{8}T[0-9]{6}Z)\Z')
NAME = re.compile(r'preinstall-([0-9]+)-([0-9]{8}T[0-9]{6}Z)\Z')


def require_regular(path):
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid():
        raise ValueError(f'expected owned regular file: {path.name}')


def require_directory(path):
    info = path.lstat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid():
        raise ValueError(f'expected owned directory: {path.name}')


def count(path):
    """Count the root and descendants by metadata, refusing links and special files."""
    info = path.lstat()
    if info.st_uid != os.getuid():
        raise ValueError(f'private root has another owner: {path.name}')
    if stat.S_ISREG(info.st_mode):
        return 1
    if not stat.S_ISDIR(info.st_mode):
        raise ValueError(f'private root contains an unexpected entry: {path.name}')
    total = 1
    with os.scandir(path) as children:
        for child in children:
            total += count(Path(child.path))
    return total


def root_count(path, root):
    info = path.lstat()
    if root.endswith('.json') and not stat.S_ISREG(info.st_mode):
        raise ValueError(f'private root is not a file: {root}')
    if not root.endswith('.json') and not stat.S_ISDIR(info.st_mode):
        raise ValueError(f'private root is not a directory: {root}')
    return count(path)


def check_parents(path, boundary):
    parent = path.parent
    while parent != boundary:
        if os.path.lexists(parent):
            require_directory(parent)
        parent = parent.parent
    require_directory(boundary)


def live_path(home, root):
    if root == 'chatgpt-registration/registrations.json':
        return home/'Library/Application Support/Fusion/Subscriptions/ChatGPT/registrations.json'
    return home/'Library/Application Support/com.obsidian-raven.fusion.mac.dev'/root


def select_prior(backups, build):
    require_directory(backups)
    matches = []
    with os.scandir(backups) as entries:
        for entry in entries:
            name = NAME.fullmatch(entry.name)
            if name and int(name.group(1)) < build:
                matches.append((name.group(2), Path(entry.path)))
    if not matches:
        return None
    newest = max(stamp for stamp, _ in matches)
    chosen = [path for stamp, path in matches if stamp == newest]
    if len(chosen) != 1:
        raise ValueError('ambiguous newest earlier paired backup')
    require_directory(chosen[0])
    return chosen[0]


def compare_opaque_tree(source, copy, *, expected_directory=True, preference=False):
    """Compare owned private trees through pinned no-follow descriptors."""
    flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC | os.O_NONBLOCK

    def stamp(info):
        return (info.st_dev, info.st_ino, info.st_mode, info.st_uid, info.st_gid,
                info.st_size, info.st_nlink, info.st_mtime_ns, info.st_ctime_ns)

    def visit(source_parent, copy_parent, source_name, copy_name, required_directory=None):
        left = os.stat(source_name, dir_fd=source_parent, follow_symlinks=False)
        right = os.stat(copy_name, dir_fd=copy_parent, follow_symlinks=False)
        directory = stat.S_ISDIR(left.st_mode)
        if (left.st_uid != os.getuid() or right.st_uid != os.getuid()
                or stat.S_IFMT(left.st_mode) != stat.S_IFMT(right.st_mode)
                or not (directory or stat.S_ISREG(left.st_mode))
                or (required_directory is not None and directory != required_directory)
                or (stat.S_IMODE(right.st_mode) != 0o600 if preference else
                    stat.S_IMODE(left.st_mode) != stat.S_IMODE(right.st_mode))
                or (not directory and (left.st_size != right.st_size
                                       or left.st_mtime_ns != right.st_mtime_ns
                                       or left.st_nlink != 1 or right.st_nlink != 1))
                or (left.st_dev, left.st_ino) == (right.st_dev, right.st_ino)):
            raise ValueError(f'scoped private root differs: {source_name}')
        kind = os.O_DIRECTORY if directory else 0
        source_fd = os.open(source_name, flags | kind, dir_fd=source_parent)
        try:
            copy_fd = os.open(copy_name, flags | kind, dir_fd=copy_parent)
        except BaseException:
            os.close(source_fd)
            raise
        try:
            if stamp(os.fstat(source_fd)) != stamp(left) or stamp(os.fstat(copy_fd)) != stamp(right):
                raise ValueError(f'scoped private root changed: {source_name}')
            if directory:
                source_names = sorted(os.listdir(source_fd))
                if source_names != sorted(os.listdir(copy_fd)):
                    raise ValueError(f'scoped private root differs: {source_name}')
                count = 1 + sum(visit(source_fd, copy_fd, child, child) for child in source_names)
            else:
                while True:
                    left_bytes = os.read(source_fd, 1024 * 1024)
                    right_bytes = os.read(copy_fd, 1024 * 1024)
                    if left_bytes != right_bytes:
                        raise ValueError(f'scoped private root differs: {source_name}')
                    if not left_bytes:
                        break
                count = 1
            if (stamp(os.fstat(source_fd)) != stamp(left)
                    or stamp(os.fstat(copy_fd)) != stamp(right)
                    or stamp(os.stat(source_name, dir_fd=source_parent, follow_symlinks=False)) != stamp(left)
                    or stamp(os.stat(copy_name, dir_fd=copy_parent, follow_symlinks=False)) != stamp(right)):
                raise ValueError(f'scoped private root changed: {source_name}')
            return count
        finally:
            os.close(source_fd)
            os.close(copy_fd)

    with directory_descriptor(source.parent) as source_parent, directory_descriptor(copy.parent) as copy_parent:
        return visit(source_parent, copy_parent, source.name, copy.name, expected_directory)


def verify_current_scoped(home, backups, build, paired):
    if (paired is None or not paired.is_absolute() or paired.parent != backups
            or not re.fullmatch(rf'scoped-preinstall-{build}-[0-9]{{8}}T[0-9]{{6}}Z', paired.name)):
        raise ValueError('current scoped paired backup is required')
    require_directory(backups)
    require_directory(paired)
    pair_info = paired.lstat()
    if stat.S_IMODE(pair_info.st_mode) != 0o700:
        raise ValueError('current scoped paired backup is not private')
    if pair_info.st_dev != backups.lstat().st_dev:
        raise ValueError('current scoped paired backup is outside the backup volume')
    receipt = verified_receipt(paired, 'scoped opaque copies and metadata inventory')
    absent = receipt.get('privateRootsAbsent')
    if (not isinstance(absent, list) or any(not isinstance(root, str) for root in absent)
            or len(absent) != len(set(absent)) or not set(absent) <= SCOPED_OPTIONAL
            or {'chats', 'chats-v2'} <= set(absent)
            or receipt.get('opaquePreferenceBackup') is not True
            or receipt.get('preferenceValuesParsed') is not False
            or receipt.get('excludedProtectedRoots') != ['subscriptions', 'account metadata']
            or receipt.get('separateGuardBaseline') not in (
                'most recent earlier full paired backup', 'earlier full paired backup when present')):
        raise ValueError('invalid current scoped backup absence inventory')
    support = home/'Library/Application Support/com.obsidian-raven.fusion.mac.dev'
    require_directory(support)
    live_citations = {path.name for path in support.iterdir() if SCOPED_CITATION.fullmatch(path.name)}
    copy_citations = {path.name for path in paired.iterdir() if SCOPED_CITATION.fullmatch(path.name)}
    if live_citations != copy_citations:
        raise ValueError('citation roots differ')
    entries = 0
    roots = (*SCOPED_ROOTS, *sorted(live_citations))
    for root in roots:
        source, copy = support/root, paired/root
        check_parents(source, home)
        check_parents(copy, paired)
        if root in absent:
            if os.path.lexists(source) or os.path.lexists(copy):
                raise ValueError(f'scoped absent root exists: {root}')
            continue
        if not os.path.lexists(source) or not os.path.lexists(copy):
            raise ValueError(f'{root} disappeared from scoped profile or backup')
        if root.endswith('.json'):
            root_count(source, root)
            root_count(copy, root)
        entries += compare_opaque_tree(source, copy, expected_directory=not root.endswith('.json'))
    expected_roots = len(roots) - len(absent)
    expected_locks = 2 + 2 * sum(root not in absent for root in ('chats', 'chats-v2')) + len(live_citations)
    if (type(receipt.get('privateRootCount')) is not int or receipt['privateRootCount'] != expected_roots
            or type(receipt.get('privateEntryCount')) is not int or receipt['privateEntryCount'] != entries
            or type(receipt.get('locksHeld')) is not int or receipt['locksHeld'] != expected_locks):
        raise ValueError('current scoped backup metadata differs from its receipt')
    if 'chats-v2' not in absent:
        active, copy = private_chat_directory(support/'chats-v2'), private_chat_directory(paired/'chats-v2')
        if (recorded_chat_inode(receipt) != active.st_ino or active.st_dev != copy.st_dev
                or identity(active) == identity(copy)):
            raise ValueError('chats-v2 identity differs')
    preferences = home/'Library/Preferences/com.obsidian-raven.fusion.mac.app.plist'
    copy_preferences = paired/'preferences/production-preferences.plist'
    check_parents(preferences, home)
    check_parents(copy_preferences, paired)
    try:
        compare_opaque_tree(preferences, copy_preferences, expected_directory=False, preference=True)
    except ValueError as error:
        raise ValueError('production preferences differ from scoped backup') from error
    if identity(paired.lstat()) != identity(pair_info) or read_receipt_from_path(paired) != receipt:
        raise ValueError('current scoped paired backup changed during verification')
    return entries


def read_receipt_from_path(path):
    with directory_descriptor(path) as directory:
        return read_receipt(directory)


def validate_earlier_scoped_inventory(path, receipt):
    """Check the earlier copy against its own receipt without using current live data."""
    def copy_count(entry):
        def stamp(info):
            return (info.st_dev, info.st_ino, info.st_mode, info.st_uid,
                    info.st_nlink, info.st_size, info.st_mtime_ns, info.st_ctime_ns)

        def visit(parent, name):
            before = os.stat(name, dir_fd=parent, follow_symlinks=False)
            directory = stat.S_ISDIR(before.st_mode)
            if (before.st_uid != os.getuid() or not (directory or stat.S_ISREG(before.st_mode))
                    or (not directory and before.st_nlink != 1)):
                raise ValueError('earlier scoped backup contains an unsafe entry')
            flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC | os.O_NONBLOCK
            descriptor = os.open(name, flags | (os.O_DIRECTORY if directory else 0), dir_fd=parent)
            try:
                if stamp(os.fstat(descriptor)) != stamp(before):
                    raise ValueError('earlier scoped backup changed during inventory')
                total = 1 + sum(visit(descriptor, child) for child in os.listdir(descriptor)) if directory else 1
                if (stamp(os.fstat(descriptor)) != stamp(before)
                        or stamp(os.stat(name, dir_fd=parent, follow_symlinks=False)) != stamp(before)):
                    raise ValueError('earlier scoped backup changed during inventory')
                return total
            finally:
                os.close(descriptor)

        with directory_descriptor(entry.parent) as parent:
            return visit(parent, entry.name)

    absent = receipt.get('privateRootsAbsent')
    if (not isinstance(absent, list) or any(not isinstance(root, str) for root in absent)
            or len(absent) != len(set(absent)) or not set(absent) <= SCOPED_OPTIONAL
            or {'chats', 'chats-v2'} <= set(absent)
            or receipt.get('opaquePreferenceBackup') is not True
            or receipt.get('preferenceValuesParsed') is not False
            or receipt.get('excludedProtectedRoots') != ['subscriptions', 'account metadata']
            or receipt.get('separateGuardBaseline') not in (
                'most recent earlier full paired backup', 'earlier full paired backup when present')):
        raise ValueError('earlier scoped backup has a malformed inventory receipt')
    citations = {entry.name for entry in path.iterdir() if SCOPED_CITATION.fullmatch(entry.name)}
    roots = (*SCOPED_ROOTS, *sorted(citations))
    count_total = 0
    for root in roots:
        entry = path/root
        check_parents(entry, path)
        if root in absent:
            if os.path.lexists(entry):
                raise ValueError('earlier scoped backup contradicts absence inventory')
            continue
        if not os.path.lexists(entry):
            raise ValueError(f'earlier scoped backup is missing {root}')
        root_info = entry.lstat()
        if not (stat.S_ISREG(root_info.st_mode) if root.endswith('.json') else stat.S_ISDIR(root_info.st_mode)):
            raise ValueError(f'earlier scoped backup has an unsafe root: {root}')
        count_total += copy_count(entry)
    lock_count = 2 + 2 * sum(root not in absent for root in ('chats', 'chats-v2')) + len(citations)
    if (type(receipt.get('privateRootCount')) is not int or receipt['privateRootCount'] != len(roots) - len(absent)
            or type(receipt.get('privateEntryCount')) is not int or receipt['privateEntryCount'] != count_total
            or type(receipt.get('locksHeld')) is not int or receipt['locksHeld'] != lock_count):
        raise ValueError('earlier scoped backup metadata differs from its receipt')
    if 'chats-v2' not in absent and recorded_chat_inode(receipt) is None:
        raise ValueError('earlier scoped backup has no valid chat identity')


def read_receipt(directory):
    receipt_name = 'VERIFIED.json'
    descriptor = os.open(receipt_name, os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC | os.O_NONBLOCK,
                         dir_fd=directory)
    with os.fdopen(descriptor, 'rb') as source:
        info = os.fstat(source.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_nlink != 1:
            raise ValueError('expected owned regular file: VERIFIED.json')
        data = source.read(1024 * 1024 + 1)
        if len(data) > 1024 * 1024:
            raise ValueError('oversized paired backup receipt')
        return json.loads(data)


def verified_receipt(prior, validation):
    with directory_descriptor(prior) as directory:
        receipt = read_receipt(directory)
    if not isinstance(receipt, dict):
        raise ValueError('newest earlier paired backup receipt is malformed')
    if receipt.get('status') != 'verified' or receipt.get('backup') != str(prior):
        raise ValueError('newest earlier paired backup has no matching verified receipt')
    if receipt.get('privateValidation') != validation:
        raise ValueError('newest earlier paired backup validation is unknown')
    require_directory(prior/'Fusion.app')
    preferences = prior/'preferences'
    require_directory(preferences)
    typed = receipt.get('allowlistedPreferenceSnapshot') is True
    opaque = receipt.get('opaquePreferenceBackup') is True and receipt.get('preferenceValuesParsed') is False
    if typed == opaque:
        raise ValueError('newest earlier paired backup has no unambiguous preference snapshot')
    require_regular(preferences/('nonsecret.plist' if typed else 'production-preferences.plist'))
    return receipt


def identity(info):
    return [info.st_dev, info.st_ino]


def recorded_chat_inode(receipt):
    inode = receipt.get('chatV2SourceInode')
    if 'chatV2SourceInode' in receipt and (type(inode) is not int or inode <= 0):
        return None
    if 'chatV2SourceIdentity' not in receipt:
        return inode
    legacy = receipt['chatV2SourceIdentity']
    if (not isinstance(legacy, list) or len(legacy) != 2
            or any(type(part) is not int for part in legacy) or legacy[1] <= 0
            or (inode is not None and inode != legacy[1])):
        return None
    return legacy[1]


def private_chat_directory(path):
    if os.path.lexists(path):
        info = path.lstat()
        if stat.S_ISDIR(info.st_mode) and info.st_uid == os.getuid() and stat.S_IMODE(info.st_mode) == 0o700:
            return info
    raise ValueError('expected private chats-v2 directory')


def chat_inventory(path):
    """Compare the backup's relative paths and stat data without reading chat bytes."""
    info = path.lstat()
    if info.st_uid != os.getuid():
        raise ValueError('chats-v2 contains an entry owned by another user')
    if stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and stat.S_IMODE(info.st_mode) == 0o600:
        return ('file', info.st_size, info.st_mtime_ns)
    if stat.S_ISDIR(info.st_mode) and stat.S_IMODE(info.st_mode) == 0o700:
        return ('directory', {entry.name: chat_inventory(entry) for entry in path.iterdir()})
    raise ValueError('chats-v2 contains an unsafe entry')


@contextmanager
def directory_descriptor(path):
    """Open an absolute directory one component at a time without following links."""
    if not path.is_absolute():
        raise ValueError('expected an absolute directory path')
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC
    descriptor = os.open('/', flags)
    try:
        for name in path.parts[1:]:
            if name == '..':
                raise ValueError('untrusted directory path')
            child = os.open(name, flags, dir_fd=descriptor)
            os.close(descriptor)
            descriptor = child
        yield descriptor
    finally:
        os.close(descriptor)


def tree_fingerprint(path):
    """Read only regular file bytes to hash an already owned legacy tree."""
    digest = hashlib.sha256()

    def stamp(info):
        return (info.st_dev, info.st_ino, info.st_mode, info.st_size, info.st_uid,
                info.st_nlink, info.st_mtime_ns, info.st_ctime_ns)

    def visit(descriptor, relative, initial):
        if initial.st_uid != os.getuid():
            raise ValueError('legacy chats contains an entry owned by another user')
        mode = stat.S_IMODE(initial.st_mode)
        if stat.S_ISDIR(initial.st_mode):
            row = [relative, 'directory', mode, initial.st_size]
        elif stat.S_ISREG(initial.st_mode) and initial.st_nlink == 1:
            file_digest = hashlib.sha256()
            for chunk in iter(lambda: os.read(descriptor, 1024 * 1024), b''):
                file_digest.update(chunk)
            row = [relative, 'file', mode, initial.st_size, file_digest.hexdigest()]
        else:
            raise ValueError('legacy chats contains a symlink or special file')
        digest.update(json.dumps(row, ensure_ascii=True, separators=(',', ':')).encode() + b'\n')
        if stat.S_ISDIR(initial.st_mode):
            for name in sorted(os.listdir(descriptor)):
                before = os.stat(name, dir_fd=descriptor, follow_symlinks=False)
                if stat.S_ISDIR(before.st_mode):
                    kind = os.O_DIRECTORY
                elif stat.S_ISREG(before.st_mode):
                    kind = os.O_NONBLOCK
                else:
                    raise ValueError('legacy chats contains a symlink or special file')
                child = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC | kind, dir_fd=descriptor)
                try:
                    if stamp(before) != stamp(os.fstat(child)):
                        raise ValueError('legacy chats changed during hashing')
                    visit(child, f'{relative}/{name}', before)
                    if stamp(before) != stamp(os.stat(name, dir_fd=descriptor, follow_symlinks=False)):
                        raise ValueError('legacy chats changed during hashing')
                finally:
                    os.close(child)
        if stamp(initial) != stamp(os.fstat(descriptor)):
            raise ValueError('legacy chats changed during hashing')

    try:
        with directory_descriptor(path) as descriptor:
            info = os.fstat(descriptor)
            visit(descriptor, '.', info)
            if stamp(info) != stamp(path.lstat()):
                raise ValueError('legacy chats changed during hashing')
            return identity(info), digest.hexdigest()
    except OSError as error:
        raise ValueError('legacy chats tree cannot be opened safely for hashing') from error


def earlier_pairs(backups, build, paired):
    pairs = []
    for path in backups.iterdir():
        name = PAIRED_NAME.fullmatch(path.name)
        if name and int(name[2]) <= build and path != paired:
            pairs.append((name[3], path, bool(name[1])))
    return sorted(pairs, reverse=True)


def portable_legacy_proof(proof):
    if not isinstance(proof, dict):
        return None
    value = dict(proof)
    # APFS can assign a different device number after a reboot.
    value.pop('device', None)
    if (set(value) != {'inode', 'treeSHA256', 'comparedBackup'}
            or type(value['inode']) is not int or value['inode'] <= 0
            or not isinstance(value['treeSHA256'], str)
            or not re.fullmatch(r'[a-f0-9]{64}', value['treeSHA256'])
            or not isinstance(value['comparedBackup'], str)
            or not PAIRED_NAME.fullmatch(value['comparedBackup'])):
        return None
    return value


def retired_tree_fingerprint(path, backups):
    ids, digest = tree_fingerprint(path)
    if ids[0] != backups.lstat().st_dev:
        raise ValueError('legacy chats tree is outside the backup volume')
    return ids, digest


def legacy_content_proof(support, backups, build, paired=None):
    retired = [path for path in support.iterdir() if path.name.startswith('chats-legacy-')]
    if len(retired) != 1 or not RETIRED_CHAT.fullmatch(retired[0].name):
        raise ValueError('expected exactly one retired legacy chats directory')
    retired = retired[0]
    pairs = earlier_pairs(backups, build, paired)
    matching = []
    recorded = None
    for date, path, scoped in pairs:
        if matching and date < matching[0][0] and recorded is not None:
            break
        require_directory(path)
        validation = 'scoped opaque copies and metadata inventory' if scoped else 'opaque copies and metadata inventory'
        if (not matching or date == matching[0][0]) and os.path.lexists(path/'chats'):
            verified_receipt(path, validation)
            matching.append((date, path))
        if scoped and recorded is None and os.path.lexists(path/'VERIFIED.json'):
            receipt = verified_receipt(path, validation)
            if 'legacyChats' in receipt:
                recorded = portable_legacy_proof(receipt['legacyChats'])
                if recorded is None:
                    raise ValueError('earlier legacy chats proof is malformed')
    if len(matching) != 1:
        raise ValueError('expected one newest paired backup containing legacy chats')
    baseline = matching[0][1]
    ids, digest = retired_tree_fingerprint(retired, backups)
    if recorded is not None and ids[1] != recorded['inode']:
        raise ValueError('previously verified legacy chats directory identity changed')
    if recorded is not None and digest != recorded['treeSHA256']:
        raise ValueError('previously verified legacy chats tree changed')
    _, expected_digest = tree_fingerprint(baseline/'chats')
    if digest != expected_digest:
        raise ValueError('legacy chats tree differs from the newest paired backup')
    if os.path.lexists(support/'chats') or identity(retired.lstat()) != ids:
        raise ValueError('legacy chats directory changed during verification')
    return {'inode': ids[1], 'treeSHA256': digest, 'comparedBackup': baseline.name}


def replace_receipt(paired, paired_identity, receipt, updated):
    with directory_descriptor(paired) as directory:
        if identity(os.fstat(directory)) != paired_identity or read_receipt(directory) != receipt:
            raise ValueError('current paired backup changed during verification')
        data = json.dumps(updated, sort_keys=True, indent=2) + '\n'
        temporary = '.verified-' + uuid.uuid4().hex
        descriptor = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW,
                             mode=0o600, dir_fd=directory)
        try:
            with os.fdopen(descriptor, 'w') as output:
                output.write(data)
                output.flush()
                os.fsync(output.fileno())
            if identity(paired.lstat()) != paired_identity or read_receipt(directory) != receipt:
                raise ValueError('current paired backup changed during verification')
            os.replace(temporary, 'VERIFIED.json', src_dir_fd=directory, dst_dir_fd=directory)
            os.fsync(directory)
        finally:
            try:
                os.unlink(temporary, dir_fd=directory)
            except FileNotFoundError:
                pass


def record_legacy_proof(paired, paired_identity, receipt, proof):
    stored = receipt.get('legacyChats', proof)
    if portable_legacy_proof(stored) != proof:
        raise ValueError('this paired backup already records different legacy chats proof')
    replace_receipt(paired, paired_identity, receipt, dict(receipt, legacyChats=stored))


def verified_backup_before_guard(path, receipt):
    # Accept only the original opaque receipt from paired_update_backup, before
    # the guard writes any legacy proof. Unknown or partial proof stays blocking.
    required = {'backup', 'status', 'privateRootCount', 'privateEntryCount', 'privateRootsAbsent',
                'privateValidation', 'locksHeld', 'excludedProtectedRoots', 'separateGuardBaseline',
                'opaquePreferenceBackup', 'preferenceValuesParsed'}
    identity_fields = {'chatV2SourceInode', 'chatV2SourceIdentity'}
    if set(receipt) - identity_fields != required or recorded_chat_inode(receipt) is None:
        return False
    absent = receipt['privateRootsAbsent']
    if (receipt['opaquePreferenceBackup'] is not True or receipt['preferenceValuesParsed'] is not False
            or receipt['excludedProtectedRoots'] != ['subscriptions', 'account metadata']
            or receipt['separateGuardBaseline'] not in (
                'most recent earlier full paired backup', 'earlier full paired backup when present')
            or not isinstance(absent, list) or not all(isinstance(root, str) for root in absent)
            or len(set(absent)) != len(absent) or not set(absent) <= SCOPED_OPTIONAL
            or 'chats' not in absent or 'chats-v2' in absent
            or any(entry.name.startswith('chats-legacy-') for entry in path.iterdir())):
        raise ValueError('stopped scoped backup has a malformed preservation receipt')
    citations = [entry.name for entry in path.iterdir() if SCOPED_CITATION.fullmatch(entry.name)]
    present = []
    for name in (*SCOPED_ROOTS, *citations):
        root = path/name
        check_parents(root, path)
        if name in absent:
            if os.path.lexists(root):
                raise ValueError('stopped scoped backup contradicts its absence inventory')
        else:
            present.append(root_count(root, name))
    expected = {'privateRootCount': len(present), 'privateEntryCount': sum(present),
                'locksHeld': 4 + len(citations)}
    if any(type(receipt[key]) is not int or receipt[key] != value for key, value in expected.items()):
        raise ValueError('stopped scoped backup metadata differs from its receipt')
    return True


def newest_scoped_receipt(backups, build, paired, *, skip_unfinished=False):
    candidates = [(date, path) for date, path, scoped in earlier_pairs(backups, build, paired) if scoped]
    for index, (date, path) in enumerate(candidates):
        if index + 1 < len(candidates) and candidates[index + 1][0] == date:
            raise ValueError('ambiguous newest earlier scoped backup')
        receipt = verified_receipt(path, 'scoped opaque copies and metadata inventory')
        if skip_unfinished and verified_backup_before_guard(path, receipt):
            continue
        return receipt
    raise ValueError('no earlier scoped legacy chats proof')


def retirement_proof(receipt, backups):
    retired = receipt.get('legacyChatsRetired', receipt.get('legacyChatsRetirementPending'))
    proof = portable_legacy_proof(receipt.get('legacyChats'))
    if (not isinstance(retired, dict) or set(retired) != {'name', 'treeSHA256', 'backup'}
            or not isinstance(retired['name'], str) or not RETIRED_CHAT.fullmatch(retired['name'])
            or not isinstance(retired['backup'], str)
            or not re.fullmatch(r'scoped-preinstall-[0-9]+-[0-9]{8}T[0-9]{6}Z', retired['backup'])
            or proof is None or retired['treeSHA256'] != proof['treeSHA256']):
        raise ValueError('legacy chats retirement proof is malformed')
    source = backups/retired['backup']
    source_receipt = verified_receipt(source, 'scoped opaque copies and metadata inventory')
    if (portable_legacy_proof(source_receipt.get('legacyChats')) != proof
            or source_receipt.get('legacyChatsRetired', source_receipt.get('legacyChatsRetirementPending')) != retired):
        raise ValueError('legacy chats retirement backup receipt differs')
    if 'legacyChatsRetired' in receipt and source_receipt.get('legacyChatsRetired') != retired:
        raise ValueError('legacy chats retirement is not complete in its backup')
    ids, digest = retired_tree_fingerprint(source/retired['name'], backups)
    if digest != retired['treeSHA256'] or ids[1] != proof['inode']:
        raise ValueError('retired legacy chats backup changed')
    baseline = proof['comparedBackup']
    validation = ('scoped ' if baseline.startswith('scoped-') else '') + 'opaque copies and metadata inventory'
    verified_receipt(backups/baseline, validation)
    if tree_fingerprint(backups/baseline/'chats')[1] != digest:
        raise ValueError('legacy chats tree differs from the newest paired backup')
    return retired, proof


def rename_exclusive(source_directory, destination_directory, name):
    # Darwin's RENAME_EXCL prevents a late destination collision from being replaced.
    rename = ctypes.CDLL(None, use_errno=True).renameatx_np
    rename.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
    rename.restype = ctypes.c_int
    encoded = os.fsencode(name)
    if rename(source_directory, encoded, destination_directory, encoded, 0x00000004):
        error = ctypes.get_errno()
        raise OSError(error, os.strerror(error))


def same_legacy_tree(recorded, proof):
    recorded, proof = portable_legacy_proof(recorded), portable_legacy_proof(proof)
    return (recorded is not None and proof is not None
            and recorded['inode'] == proof['inode'] and recorded['treeSHA256'] == proof['treeSHA256'])


def retire_legacy(support, backups, build, paired, pair_identity, receipt, proof):
    names = [path.name for path in support.iterdir() if path.name.startswith('chats-legacy-')]
    if len(names) != 1 or not RETIRED_CHAT.fullmatch(names[0]):
        raise ValueError('expected exactly one retired legacy chats directory')
    # Never bootstrap deletion from the proof being created by this installation.
    earlier = newest_scoped_receipt(backups, build, paired)
    if not same_legacy_tree(earlier.get('legacyChats'), proof) or 'legacyChatsRetired' in earlier:
        raise ValueError('newest earlier scoped legacy chats proof differs')
    retired = dict(name=names[0], treeSHA256=proof['treeSHA256'], backup=paired.name)
    stored = receipt.get('legacyChats')
    pending_proof = dict(proof, device=stored['device']) if isinstance(stored, dict) and 'device' in stored else proof
    pending = dict(receipt, legacyChats=pending_proof, legacyChatsRetirementPending=retired)
    if 'legacyChatsRetirementPending' in receipt and receipt['legacyChatsRetirementPending'] != retired:
        raise ValueError('pending legacy chats retirement differs')
    with directory_descriptor(support) as live, directory_descriptor(paired) as backup:
        if identity(os.fstat(backup)) != pair_identity or os.fstat(live).st_dev != os.fstat(backup).st_dev:
            raise ValueError('legacy retirement requires the same verified backup volume')
        if os.path.lexists(paired/names[0]):
            raise ValueError('legacy retirement backup destination already exists')
        replace_receipt(paired, pair_identity, receipt, pending)
        ids, digest = retired_tree_fingerprint(support/names[0], backups)
        if ids[1] != proof['inode'] or digest != proof['treeSHA256']:
            raise ValueError('legacy chats changed before retirement')
        rename_exclusive(live, backup, names[0])
        os.fsync(backup)
        os.fsync(live)
        if tree_fingerprint(paired/names[0]) != (ids, digest):
            raise ValueError('legacy chats changed during retirement; pending backup retained')
    complete_retirement(paired, pair_identity, pending, retired, proof)
    print(f'Removed live legacy directory (retained in paired backup): {support/names[0]}', flush=True)


def complete_retirement(paired, pair_identity, receipt, retired, proof):
    stored = receipt.get('legacyChats', proof)
    if portable_legacy_proof(stored) != proof:
        raise ValueError('this paired backup already records different legacy chats proof')
    updated = dict(receipt, legacyChats=stored, legacyChatsRetired=retired)
    updated.pop('legacyChatsRetirementPending', None)
    replace_receipt(paired, pair_identity, receipt, updated)


def verify_chats_rename(support, backups, build, paired):
    active = support/'chats-v2'
    current_identity = identity(private_chat_directory(active))
    if (paired is None or paired.parent != backups
            or not re.fullmatch(rf'scoped-preinstall-{build}-[0-9]{{8}}T[0-9]{{6}}Z', paired.name)):
        raise ValueError('a verified paired backup for this build is required for chats-v2')
    require_directory(paired)
    pair_info = paired.lstat()
    if stat.S_IMODE(pair_info.st_mode) != 0o700:
        raise ValueError('current paired backup is not private')
    pair_receipt = verified_receipt(paired, 'scoped opaque copies and metadata inventory')
    copy_identity = identity(private_chat_directory(paired/'chats-v2'))
    if (recorded_chat_inode(pair_receipt) != current_identity[1]
            or not current_identity[0] == copy_identity[0] == pair_info.st_dev == backups.lstat().st_dev
            or copy_identity == current_identity
            or chat_inventory(active) != chat_inventory(paired/'chats-v2')
            or identity(private_chat_directory(active)) != current_identity
            or identity(private_chat_directory(paired/'chats-v2')) != copy_identity):
        raise ValueError('chats-v2 differs from the current paired backup')
    legacy = [path for path in support.iterdir() if path.name.startswith('chats-legacy-')]
    if not legacy:
        local = pair_receipt.get('legacyChatsRetired', pair_receipt.get('legacyChatsRetirementPending'))
        local_recorded = 'legacyChatsRetired' in pair_receipt or 'legacyChatsRetirementPending' in pair_receipt
        if local_recorded and not isinstance(local, dict):
            raise ValueError('legacy chats retirement proof is malformed')
        same_pair = local_recorded and local.get('backup') == paired.name
        if 'legacyChatsRetirementPending' in pair_receipt and not same_pair:
            raise ValueError('pending retirement belongs to a different installation')
        earlier = newest_scoped_receipt(backups, build, paired, skip_unfinished=not same_pair)
        if same_pair:
            # A retry may finish its own move, but still needs the prior verified tree proof.
            proof = pair_receipt.get('legacyChats')
            if not isinstance(proof, dict) or not same_legacy_tree(earlier.get('legacyChats'), proof):
                raise ValueError('newest earlier scoped legacy chats proof differs')
            receipt = pair_receipt
        else:
            receipt = earlier
            if 'legacyChatsRetired' not in receipt:
                raise ValueError('newest earlier scoped receipt has no legacy chats retirement')
            if local_recorded and local != receipt['legacyChatsRetired']:
                raise ValueError('current retirement differs from newest earlier scoped receipt')
        retired, proof = retirement_proof(receipt, backups)
        baselines = [(date, path, scoped) for date, path, scoped in earlier_pairs(backups, build, paired)
                     if os.path.lexists(path/'chats')]
        if not baselines or (len(baselines) > 1 and baselines[0][0] == baselines[1][0]):
            raise ValueError('expected one newest paired backup containing legacy chats')
        _, baseline, scoped = baselines[0]
        verified_receipt(baseline, ('scoped ' if scoped else '') + 'opaque copies and metadata inventory')
        if tree_fingerprint(baseline/'chats')[1] != proof['treeSHA256']:
            raise ValueError('legacy chats tree differs from the newest paired backup')
        return identity(pair_info), pair_receipt, {'retired': retired, 'proof': proof}
    if 'legacyChatsRetired' in pair_receipt:
        raise ValueError('legacy chats reappeared after retirement')
    return identity(pair_info), pair_receipt, legacy_content_proof(support, backups, build, paired)


def guard(home, backups, build, paired=None, retire=False, check_scoped=False):
    if check_scoped:
        entries = verify_current_scoped(home, backups, build, paired)
        print(f'Private-root baseline: {paired}', flush=True)
        print(f'Private-root scoped entries verified: {entries}', flush=True)
        return
    prior = select_prior(backups, build)
    if prior is None:
        support = home/'Library/Application Support/com.obsidian-raven.fusion.mac.dev'
        require_directory(support)
        if any(path.name.startswith('chats-legacy-') for path in support.iterdir()):
            raise ValueError('legacy chats require an earlier full backup')
        if any(scoped for _, _, scoped in earlier_pairs(backups, build, paired)):
            earlier_receipt = newest_scoped_receipt(backups, build, paired)
            validate_earlier_scoped_inventory(Path(earlier_receipt['backup']), earlier_receipt)
        entries = verify_current_scoped(home, backups, build, paired)
        print(f'Private-root baseline: {paired}', flush=True)
        print(f'Private-root scoped entries verified: {entries}', flush=True)
        return
    print(f'Private-root baseline: {prior}', flush=True)
    receipt = verified_receipt(prior, 'opaque copies and metadata inventory')
    absent = receipt.get('privateRootsAbsent')
    if (not isinstance(absent, list) or any(not isinstance(root, str) for root in absent)
            or len(set(absent)) != len(absent) or any(root not in OPTIONAL for root in absent)):
        raise ValueError('invalid prior private-root absence inventory')
    previous = {}
    for root in ROOTS:
        path = prior/root
        check_parents(path, prior)
        if root in absent:
            if os.path.lexists(path):
                raise ValueError(f'prior absent root exists: {root}')
        elif not os.path.lexists(path):
            raise ValueError(f'prior root missing: {root}')
        else:
            previous[root] = root_count(path, root)
    if (receipt.get('privateRootCount') != len(previous)
            or receipt.get('privateEntryCount') != sum(previous.values())):
        raise ValueError('prior paired backup metadata does not match its verified receipt')
    compared = []
    rename_proof = None
    for root in ROOTS:
        path = live_path(home, root)
        check_parents(path, home)
        if not os.path.lexists(path):
            if root == 'chats' and root in previous:
                try:
                    rename_proof = verify_chats_rename(path.parent, backups, build, paired)
                except ValueError as error:
                    raise ValueError(f'chats disappeared (prior {previous[root]}): {error}') from error
                state = 'retirement' if 'retired' in rename_proof[2] else 'rename'
                compared += [f'verified legacy chats {state}', 'chats-v2 matches current paired backup']
                continue
            if root in previous:
                raise ValueError(f'{root} disappeared (prior {previous[root]})')
            compared.append(f'{root} absent/absent')
            continue
        current = root_count(path, root)
        old = previous.get(root)
        if old is not None and current * 2 < old:
            raise ValueError(f'{root} shrank from {old} to {current} entries')
        compared.append(f'{root} {current}/{old if old is not None else "absent"}')
    if rename_proof is not None:
        paired_identity, pair_receipt, proof = rename_proof
        if 'retired' in proof:
            if 'legacyChatsRetirementPending' in pair_receipt:
                with directory_descriptor(live_path(home, 'chats').parent) as directory:
                    os.fsync(directory)
            complete_retirement(paired, paired_identity, pair_receipt, proof['retired'], proof['proof'])
        elif retire:
            retire_legacy(live_path(home, 'chats').parent, backups, build, paired, paired_identity, pair_receipt, proof)
        else:
            record_legacy_proof(paired, paired_identity, pair_receipt, proof)
    for row in compared:
        print(f'Private-root entries: {row}')


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--home', type=Path, required=True)
    parser.add_argument('--backups', type=Path, required=True)
    parser.add_argument('--build', type=int, required=True)
    parser.add_argument('--paired-backup', type=Path)
    parser.add_argument('--retire-legacy', action='store_true')
    parser.add_argument('--check-scoped', action='store_true')
    args = parser.parse_args()
    try:
        if not args.home.is_absolute() or not args.backups.is_absolute() or args.build <= 0:
            raise ValueError('home, backup root, and build must be absolute and valid')
        guard(args.home, args.backups, args.build, args.paired_backup, args.retire_legacy, args.check_scoped)
    except (OSError, ValueError, json.JSONDecodeError) as error:
        print(f'Private-root install guard refused: {error}', file=sys.stderr)
        sys.exit(1)
